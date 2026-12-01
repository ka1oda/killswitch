"""Check the installed app's process attribution against a disposable TCP client."""
from pathlib import Path
import plistlib
import socket
import subprocess
import sys
import tempfile

from verify_outage import fixture


def check(bundle):
    contents = bundle / "Contents"
    metadata = plistlib.loads((contents / "Info.plist").read_bytes())
    assert not metadata.get("LSUIElement")
    assert (contents / "Resources" / metadata["CFBundleIconFile"]).is_file()
    host = contents / "MacOS" / metadata["CFBundleExecutable"]
    with tempfile.TemporaryDirectory() as directory, socket.socket() as server:
        app, binary = fixture(Path(directory), "TestClient", """
            #include <arpa/inet.h>
            #include <stdlib.h>
            #include <unistd.h>
            int main(int argc, char **argv) {
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                struct sockaddr_in addr = {0};
                addr.sin_family = AF_INET;
                addr.sin_port = htons(atoi(argv[1]));
                addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                if (connect(fd, (struct sockaddr *)&addr, sizeof addr)) return 1;
                char byte;
                return read(fd, &byte, 1) < 0;
            }
        """)
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        server.settimeout(5)
        client = subprocess.Popen([binary, str(server.getsockname()[1])])
        try:
            conn, _ = server.accept()
            with conn:
                alias = app.with_name("Alias.app")
                alias.symlink_to(app, target_is_directory=True)
                for candidate in dict.fromkeys([app, app.resolve(), alias]):
                    report = subprocess.check_output([host, "--observe-app", candidate], text=True, timeout=20)
                    assert "TestClient (" + str(client.pid) + ")" in report and "127.0.0.1" in report, report
        finally:
            if client.poll() is None:
                client.terminate()
            client.wait()
        report = subprocess.check_output([host, "--observe-app", app], text=True, timeout=10)
        assert "No running processes" in report, report
    print("PASS: Dock metadata, bundled icon, selected app's real TCP connection and closed process")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
