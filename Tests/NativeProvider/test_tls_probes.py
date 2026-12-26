"""Exercise CFNetwork's live TLS error mapping on loopback without trusting a test certificate."""
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading

repo = Path(__file__).resolve().parents[2]


def check(executable, mode, context):
    stop = threading.Event()
    results = []
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(0.25)

        def respond():
            while not stop.is_set():
                try:
                    conn, _ = listener.accept()
                except socket.timeout:
                    continue
                with conn:
                    conn.settimeout(5)
                    if mode == "closed":
                        hello = conn.recv(16384)
                        results.append(hello.startswith(b"\x16"))
                        conn.shutdown(socket.SHUT_RDWR)
                    else:
                        try:
                            with context.wrap_socket(conn, server_side=True) as secure:
                                results.append(not secure.recv(1))
                        except (ssl.SSLError, ConnectionResetError):
                            results.append(True)

        thread = threading.Thread(target=respond)
        thread.start()
        try:
            subprocess.run([executable, str(listener.getsockname()[1]), mode], check=True, timeout=15)
        finally:
            stop.set()
            thread.join()
    assert results and all(results), "Expected a TLS failure before any HTTP data"


with tempfile.TemporaryDirectory(prefix="mochi-tls-probes-") as root:
    temp = Path(root)
    exe = temp / "probe"
    cert, key = temp / "test.crt", temp / "test.key"
    os.environ["CFFIXED_USER_HOME"] = root
    subprocess.run(["swiftc", "-parse-as-library", "Sources/KCloudPlus/MochiLanguage.swift",
                    "Sources/KCloudPlus/DAVProbe.swift", "Tests/NativeProvider/ProbeTLSChecks.swift",
                    "-o", exe], cwd=repo, check=True)
    subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-days", "1", "-subj", "/CN=localhost", "-keyout", key, "-out", cert],
                   capture_output=True, check=True)
    server = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    server.load_cert_chain(cert, key)
    for scenario in ("closed", "untrusted"):
        check(exe, scenario, server)
