"""Run the native File Provider DAV write checks against macOS's loopback Apache mod_dav."""
from pathlib import Path
import json
import os
import select
import socket
import subprocess
import tempfile
import time
import uuid

repo = Path(__file__).resolve().parents[2]
sources = ["FinderTrash", "DAVSharedTypes", "DAVFiles", "DAVProbe", "Pan123WebDAV", "ManagedUpload", "LocalCacheDownload", "UploadEvidence", "ProviderDAVWrites", "ProviderRecovery"]
with tempfile.TemporaryDirectory(prefix="kcloud-native-dav-") as folder:
    root = Path(folder).resolve()
    # Keep Foundation's per-user recovery journals and metadata inside this test run.
    os.environ["CFFIXED_USER_HOME"] = str(root)
    issues = root / "issues"
    broker_sources = ["FinderTrash", "CacheDiskUsage", "FinderOfflineReadiness", "UploadEvidence", "NativeProviderBridge", "NativeProviderVault", "QuietKeychain", "DAVProbe"]
    subprocess.run(["swiftc", str(repo / "Sources/KCloudPlus/MochiLanguage.swift"), "-parse-as-library",
                    *(str(repo / "Sources/KCloudPlus" / (name + ".swift")) for name in broker_sources),
                    *(str(repo / "NativeBroker" / (name + ".swift")) for name in ["DomainManager", "DomainActivity", "DomainIssues"]),
                    str(repo / "NativeProvider/ProviderLocalMetadata.swift"), str(repo / "NativeProvider/SystemSetPage.swift"),
                    str(repo / "Tests/NativeProvider/IssueChecks.swift"),
                    "-o", str(issues)], check=True)
    subprocess.run([issues], check=True)
    # Link each fixture against the full provider. Neither registers a domain.
    shared = list(dict.fromkeys(sources + broker_sources + ["NativeRetentionStore"]))
    for fixture in ["InspectorReleaseChecks", "RepairStatusChecks"]:
        executable = root / fixture
        subprocess.run(["swiftc", str(repo / "Sources/KCloudPlus/MochiLanguage.swift"), "-swift-version", "5", "-parse-as-library",
                        *(str(repo / "Sources/KCloudPlus" / (name + ".swift")) for name in shared),
                        *map(str, sorted((repo / "NativeProvider").glob("*.swift"))),
                        str(repo / "Tests/NativeProvider" / (fixture + ".swift")),
                        "-o", str(executable)], check=True)
        subprocess.run([executable], check=True)
    check = root / "checks"
    subprocess.run(["swiftc", str(repo / "Sources/KCloudPlus/MochiLanguage.swift"), "-swift-version", "5", "-parse-as-library",
                    *(str(repo / "Sources/KCloudPlus" / (name + ".swift")) for name in sources),
                    str(repo / "NativeProvider/FolderImport.swift"), str(repo / "NativeProvider/ProviderUploadOrigin.swift"),
                    str(repo / "NativeProvider/ProtectedTrash.swift"), str(repo / "Tests/NativeProvider/ProtectedTrashChecks.swift"),
                    str(repo / "Tests/NativeProvider/DAVWriteChecks.swift"), "-o", str(check)], check=True)
    item_sources = ["DAVSharedTypes", "DAVFiles", "DAVProbe", "Pan123WebDAV", "CacheDiskUsage", "NativeRetentionStore", "UploadEvidence"]
    provider_sources = ["ProviderItem", "ProviderLocalMetadata", "NativeProviderIndex", "ProviderPages", "ProviderLastUse", "SystemSetPage", "ProviderCacheDisk"]
    for name in ["ItemChecks", "EnumerationChecks", "DirectoryRepairChecks", "CacheEnumerationChecks"]:
        executable = root / name
        subprocess.run(["swiftc", str(repo / "Sources/KCloudPlus/MochiLanguage.swift"), "-parse-as-library",
                        *(str(repo / "Sources/KCloudPlus" / (value + ".swift")) for value in item_sources),
                        *(str(repo / "NativeProvider" / (value + ".swift")) for value in provider_sources),
                        str(repo / "Tests/NativeProvider" / (name + ".swift")), "-o", str(executable)], check=True)
        subprocess.run([executable], check=True)
    download = root / "downloads"
    subprocess.run(["swiftc", str(repo / "Sources/KCloudPlus/MochiLanguage.swift"), "-parse-as-library",
                    *(str(repo / "Sources/KCloudPlus" / (value + ".swift")) for value in [*item_sources, "LocalCacheDownload"]),
                    *(str(repo / "NativeProvider" / (value + ".swift")) for value in ["ProviderItem", "ProviderLocalMetadata", "ProviderDownload"]),
                    str(repo / "Tests/NativeProvider/DownloadChecks.swift"), "-o", str(download)], check=True)
    with tempfile.TemporaryDirectory(dir=root) as snapshot:
        server = subprocess.Popen(["/usr/bin/python3", str(repo / "Tests/Fixtures/cache_server.py")], stdout=subprocess.PIPE, text=True)
        try:
            assert select.select([server.stdout], [], [], 10)[0]
            port = int(server.stdout.readline().strip())
            subprocess.run([download, f"http://127.0.0.1:{port}/dav", snapshot], check=True, timeout=35)
        finally:
            server.terminate()
            server.wait(timeout=5)
    metadata = root / "metadata"
    subprocess.run(["swiftc", str(repo / "Sources/KCloudPlus/MochiLanguage.swift"), "-parse-as-library", str(repo / "NativeProvider/ProviderLocalMetadata.swift"),
                    str(repo / "Sources/KCloudPlus/UploadEvidence.swift"), str(repo / "Sources/KCloudPlus/DAVProbe.swift"),
                    str(repo / "Tests/NativeProvider/MetadataChecks.swift"), "-o", str(metadata)], check=True)
    key = str(uuid.uuid4())
    observer = subprocess.Popen([metadata, "watch", key], stdout=subprocess.PIPE, text=True)
    try:
        assert select.select([observer.stdout], [], [], 10)[0] and observer.stdout.readline().strip() == "ready"
        subprocess.run([metadata, "write", key], check=True, timeout=10)
        result, _ = observer.communicate(timeout=12)
        if observer.returncode:
            raise subprocess.CalledProcessError(observer.returncode, observer.args)
        print(result.strip())
    finally:
        if observer.poll() is None:
            observer.kill()
            observer.wait()
    subprocess.run([metadata, "read", key], check=True)
    (root / "webdav").mkdir()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    modules = ["mpm_prefork", "unixd", "authn_core", "authn_file", "authz_core",
               "authz_user", "auth_basic", "dav", "dav_fs"]
    conf = root / "httpd.conf"
    conf.write_text("".join(f"LoadModule {m}_module /usr/libexec/apache2/mod_{m}.so\n" for m in modules) +
                    f'ServerRoot "{root}"\nServerName localhost\nKeepAlive Off\nListen 127.0.0.1:{port}\n'
                    f'PidFile "{root}/pid"\nErrorLog "{root}/error"\nDocumentRoot "{root}"\n'
                    f'DavLockDB "{root}/DavLock"\n<Directory "{root}/webdav">\nDav On\n'
                    f'AuthType Basic\nAuthName fixture\nAuthUserFile "{root}/users"\nRequire valid-user\n</Directory>\n')
    subprocess.run(["htpasswd", "-ci", str(root / "users"), "fixture"], input=b"test-only\n",
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    httpd = subprocess.Popen(["/usr/sbin/httpd", "-X", "-f", str(conf)], stderr=subprocess.DEVNULL)
    try:
        for _ in range(50):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                    break
            except OSError:
                time.sleep(0.1)
        subprocess.run([check], input=json.dumps({"endpoint": f"http://127.0.0.1:{port}/webdav",
                         "username": "fixture", "password": "test-only"}).encode(), check=True, timeout=120)
    finally:
        httpd.terminate()
        httpd.wait(timeout=5)
