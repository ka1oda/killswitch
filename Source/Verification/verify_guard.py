"""Exercise the packaged process guard using disposable children and an isolated recovery journal."""
import os
from pathlib import Path
import plistlib
import select
import signal
import subprocess
import sys
import tempfile
import time


def expect(stream, byte, timeout=4):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if select.select([stream], [], [], max(0, end - time.monotonic()))[0]:
            value = os.read(stream.fileno(), 1)
            if value == byte:
                return
            if not value:
                raise RuntimeError("guard exited before state " + repr(byte))
    raise TimeoutError("missing guard state " + repr(byte))


def state(child, stopped):
    end = time.monotonic() + 3
    while time.monotonic() < end:
        pid, status = os.waitpid(child.pid, os.WUNTRACED | os.WCONTINUED | os.WNOHANG)
        if pid and (os.WIFSTOPPED(status) if stopped else os.WIFCONTINUED(status)):
            return
        time.sleep(0.02)
    raise RuntimeError(f"child {child.pid} did not reach stopped={stopped}")


def check(guard, root):
    app = root / "Fixture.app"
    contents = app / "Contents"
    executable = contents / "MacOS" / "wait"
    executable.parent.mkdir(parents=True)
    subprocess.run(["xcrun", "clang", "-x", "c", "-", "-o", executable], check=True,
                   input=b"#include <unistd.h>\nint main(void) { sleep(120); }\n")
    (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleExecutable="wait", CFBundleIdentifier="test.killswitch.fixture", CFBundlePackageType="APPL")))
    env = dict(os.environ, CFFIXED_USER_HOME=str(root))
    def start():
        return subprocess.Popen([guard, app], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
    target = subprocess.Popen([executable, "120"])
    outside = subprocess.Popen(["/bin/sleep", "120"])
    already_stopped = subprocess.Popen([executable, "120"])
    children = [target, outside, already_stopped]
    worker = None
    try:
        already_stopped.send_signal(signal.SIGSTOP)
        state(already_stopped, True)
        worker = start()
        expect(worker.stdout, b"P")
        state(target, True)
        assert subprocess.run([guard, "--recover"], env=env).returncode == 3
        assert os.waitpid(outside.pid, os.WUNTRACED | os.WNOHANG) == (0, 0)
        worker.stdin.write(b"G")
        worker.stdin.flush()
        expect(worker.stdout, b"G")
        state(target, False)
        assert os.waitpid(already_stopped.pid, os.WCONTINUED | os.WNOHANG) == (0, 0)
        expect(worker.stdout, b"P", timeout=9)
        state(target, True)
        late = subprocess.Popen([executable, "120"])
        children.append(late)
        state(late, True)
        worker.stdin.close()
        assert worker.wait(timeout=4) == 0
        state(target, False)
        state(late, False)
        worker = start()
        expect(worker.stdout, b"P")
        state(target, True)
        worker.kill()
        worker.wait(timeout=4)
        result = subprocess.run([guard, "--recover"], env=env, check=True, capture_output=True, text=True)
        assert int(result.stdout) == 2, result.stdout
        empty = subprocess.run([guard, "--recover"], env=env, check=True, capture_output=True, text=True)
        assert int(empty.stdout) == 0, empty.stdout
        state(target, False)
        state(late, False)
        print("PASS: real STOP/CONT, unrelated and pre-stopped children, exclusive worker, "
              "grant expiry, new process, host disconnect and crash recovery")
    finally:
        if worker and worker.poll() is None:
            worker.kill()
            worker.wait()
        for child in children:
            child.kill()
            child.wait()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        check(str(Path(sys.argv[1]).resolve()), Path(directory))
