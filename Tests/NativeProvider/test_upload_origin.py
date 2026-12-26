"""Exercise Finder upload cancellation on real APFS vnodes and a loopback WebDAV server."""
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="mochimount-origin-") as tmp:
    scratch = Path(tmp)
    executable = scratch / "checks"
    shared = ["DAVFiles", "DAVSharedTypes", "DAVProbe", "Pan123WebDAV", "ManagedUpload", "ProviderDAVWrites", "ProviderRecovery", "LocalCacheDownload", "UploadEvidence",
              "CacheDiskUsage", "FinderOfflineReadiness", "FinderTrash", "NativeProviderBridge", "NativeProviderVault", "QuietKeychain", "NativeRetentionStore"]
    sources = [repo / "Sources/KCloudPlus/MochiLanguage.swift", *(repo / "Sources/KCloudPlus" / (name + ".swift") for name in shared),
               *sorted((repo / "NativeProvider").glob("*.swift"))]
    for main, program in [("OfflineReadinessChecks", scratch / "readiness"), ("UploadOriginChecks", executable)]:
        subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "5", *map(str, sources),
                        str(repo / "Tests/NativeProvider" / (main + ".swift")), "-o", str(program)], check=True)
        if main == "OfflineReadinessChecks":
            subprocess.run([program], check=True, timeout=30)
    server = subprocess.Popen(["/usr/bin/python3", str(repo / "Tests/Fixtures/upload_server.py")],
                              stdout=subprocess.PIPE, text=True)
    try:
        port = int(server.stdout.readline().strip())
        subprocess.run([executable, str(scratch), f"http://127.0.0.1:{port}"], check=True, timeout=45)
    finally:
        server.terminate()
        server.wait(timeout=5)
