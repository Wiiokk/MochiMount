"""Exercise Finder upload cancellation on real APFS vnodes and a loopback WebDAV server."""
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="mochimount-origin-") as tmp:
    scratch = Path(tmp)
    executable = scratch / "checks"
    shared = ["DAVFiles", "DAVSharedTypes", "DAVProbe", "Pan123WebDAV", "ManagedUpload", "LocalCacheDownload", "UploadEvidence",
              "CacheDiskUsage", "NativeProviderBridge", "NativeProviderVault", "QuietKeychain", "NativeRetentionStore"]
    subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "5",
                    *(str(repo / "Sources/KCloudPlus" / (name + ".swift")) for name in shared),
                    *map(str, sorted((repo / "NativeProvider").glob("*.swift"))),
                    str(repo / "Tests/NativeProvider/UploadOriginChecks.swift"), "-o", str(executable)], check=True)
    server = subprocess.Popen(["/usr/bin/python3", str(repo / "Tests/Fixtures/upload_server.py")],
                              stdout=subprocess.PIPE, text=True)
    try:
        port = int(server.stdout.readline().strip())
        subprocess.run([executable, str(scratch), f"http://127.0.0.1:{port}"], check=True, timeout=45)
    finally:
        server.terminate()
        server.wait(timeout=5)
