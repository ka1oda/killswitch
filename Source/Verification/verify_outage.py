"""Run the host decision loop and packaged guard against an isolated, lossy socket pair."""
import os
from pathlib import Path
import plistlib
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

from verify_guard import expect, state


def fixture(root, name, source):
    app = root / (name + ".app")
    binary = app / "Contents" / "MacOS" / name
    binary.parent.mkdir(parents=True)
    subprocess.run(["xcrun", "clang", "-x", "c", "-", "-o", binary], input=source.encode(), check=True)
    (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleExecutable=name, CFBundleIdentifier="test.kill-switch." + name, CFBundlePackageType="APPL")))
    return app, binary


def check(root, guard, driver):
    app, counter = fixture(root, "Counter", """
    #include <stdint.h>
    #include <unistd.h>
    int main(void) {
        for (uint32_t seq = 1;; ++seq) {
            if (write(1, &seq, sizeof seq) != sizeof seq) return 1;
            usleep(30000);
        }
    }""")
    vpn_app, vpn_exe = fixture(root, "VPN", "#include <unistd.h>\nint main(void){for(;;) pause();}")
    allowed = b"192.0.2.31"
    replies = [allowed, allowed]
    pairs = [socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM) for _ in replies]
    stop_server = threading.Event()
    reply_delay = 0.0
    def serve():
        servers = [peer for _, peer in pairs]
        while not stop_server.is_set():
            ready = select.select(servers, [], [], .05)[0]
            if ready and reply_delay:
                # Both probes run concurrently. Collect their requests during the delay.
                time.sleep(reply_delay)
                ready = select.select(servers, [], [], 0)[0]
            for peer in ready:
                request = peer.recv(64)
                address = replies[servers.index(peer)]
                if address is not None:
                    if peer is servers[0]:
                        kind, length, cookie, transaction = struct.unpack("!HHI12s", request)
                        assert (kind, length, cookie) == (1, 0, 0x2112A442)
                        mapped = int.from_bytes(socket.inet_aton(address.decode()), "big") ^ cookie
                        peer.send(struct.pack("!HHI12sHHBBHI", 0x101, 12, cookie, transaction,
                                              0x20, 8, 0, 1, 53269 ^ (cookie >> 16), mapped))
                    else:
                        peer.send(address)
    server = threading.Thread(target=serve, daemon=True)
    server.start()
    children = []
    def launch(args, **kw):
        child = subprocess.Popen(args, **kw)
        children.append(child)
        return child
    try:
        vpn = launch([vpn_exe])
        target = launch([counter], stdout=subprocess.PIPE)
        worker = launch([guard, app], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        env=dict(os.environ, CFFIXED_USER_HOME=str(root)))
        fds = [client.fileno() for client, _ in pairs]
        reply_delay = 1.10
        host = launch([driver, vpn_app, allowed.decode(), *map(str, fds)], pass_fds=fds,
                      stdin=subprocess.PIPE, stdout=worker.stdin)
        expect(worker.stdout, b"G", 4)
        assert not select.select([worker.stdout], [], [], 3)[0], "slow healthy probes caused a pause"
        reply_delay = 0.0
        # Wait for pending slow replies to drain before measuring a separate outage.
        time.sleep(1.5)
        print("PASS: sustained 1.10 s probes keep the guard running")
        os.set_blocking(target.stdout.fileno(), False)
        def read_counter():
            data = os.read(target.stdout.fileno(), 65536)
            assert data and len(data) % 4 == 0
            return [int.from_bytes(data[n:n+4], sys.byteorder) for n in range(0, len(data), 4)]
        time.sleep(.12)
        before = read_counter()
        # Start immediately after a known good grant. Keep the VPN process running.
        started = time.monotonic()
        replies[:] = [None, None]
        expect(worker.stdout, b"P", 6.4)
        latency = time.monotonic() - started
        state(target, True)
        # Read buffered output after STOP, then verify that the counter actually remains still.
        buffered = read_counter() if select.select([target.stdout], [], [], 0)[0] else []
        assert (buffered or before)[-1] >= before[-1]
        time.sleep(max(0, started + 6.5 - time.monotonic()))
        assert not select.select([target.stdout], [], [], 0)[0]
        replies[:] = [allowed, allowed]
        expect(worker.stdout, b"G", 4)
        state(target, False)
        assert select.select([target.stdout], [], [], 1)[0]
        assert read_counter()[0] == (buffered or before)[-1] + 1
        print(f"2.00 s packet-loss simulation: STOP in {latency:.3f} s, same PID and next counter value")
        # Stop the selected VPN while both probes would still return the allowed address.
        started = time.monotonic()
        vpn.terminate()
        vpn.wait()
        expect(worker.stdout, b"P", 1.5)
        state(target, True)
        print(f"VPN process exit: STOP in {time.monotonic()-started:.3f} s")
        replies[1] = b"192.0.2.99"
        launch([vpn_exe])
        assert not select.select([worker.stdout], [], [], 1.3)[0], "wrong SOCKS IP granted a resume"
        replies[1] = allowed
        expect(worker.stdout, b"G")
        state(target, False)
        replies[0] = b"192.0.2.99"
        expect(worker.stdout, b"P", 2)
        state(target, True)
        replies[0] = allowed
        expect(worker.stdout, b"G", 3)
        state(target, False)
        print("PASS: changed STUN mapped IPv4 pauses; allowed IPv4 resumes")
        host.stdin.write(b"D")
        host.stdin.flush()
        expect(worker.stdout, b"P", 1)
        state(target, True)
        host.stdin.write(b"N")
        host.stdin.flush()
        expect(worker.stdout, b"G")
        state(target, False)
        print("PASS: VPN restart with wrong IP stays paused; correct IP and restored network resume")
    finally:
        stop_server.set()
        server.join()
        for child in reversed(children):
            if child.poll() is None:
                child.kill()
            child.wait()
        for pair in pairs:
            for sock in pair:
                sock.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        source = Path(__file__).resolve().parents[1]
        driver = root / "driver"
        subprocess.run(["xcrun", "swiftc", "-target", "arm64-apple-macos13.0", "-module-cache-path",
                        os.getenv("KILLSWITCH_BUILD_CACHE", str(root / "cache")),
                        source / "macOS/Host/STUN.swift", source / "macOS/Host/IPDiagnostics.swift",
                        source / "macOS/Host/ConnectionWatch.swift",
                        source / "Verification/ConnectionDriver.swift", "-o", driver], check=True)
        check(root, str(Path(sys.argv[1]).resolve()), driver)
