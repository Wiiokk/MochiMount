"""Exercise a nested, ad-hoc signed status helper with a mock delegate and no user domain."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time


def sign(folder, name, identifier, binary):
    contents = folder / "Contents"
    exe = contents / "MacOS" / name
    exe.parent.mkdir(parents=True, exist_ok=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier=identifier, CFBundleName=name, CFBundleExecutable=name,
        CFBundlePackageType="APPL", CFBundleShortVersionString="1.0", CFBundleVersion="1", LSUIElement=True)))
    shutil.copy2(binary, exe)
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", folder], check=True)
    return exe


repo = Path(__file__).resolve().parents[2]
sources = ["CacheDiskUsage", "FinderTrash", "FinderOfflineReadiness", "UploadEvidence", "NativeBrokerProtocol",
           "NativeProviderBridge", "NativeProviderVault", "QuietKeychain", "DAVProbe", "BrokerStatusChannel"]
with tempfile.TemporaryDirectory(prefix="mm-status-test.") as d:
    root = Path(d).resolve()
    binary = root / "fixture"
    host = root / "Probe.app"
    subprocess.run(["swiftc", str(repo / "Sources/KCloudPlus/MochiLanguage.swift"), "-parse-as-library", *(repo / "Sources/KCloudPlus" / (name + ".swift") for name in sources),
                    repo / "NativeBroker/Status.swift", repo / "Tests/NativeProvider/BrokerStatusChecks.swift",
                    "-o", binary], check=True)
    helper = sign(host / "Contents/Library/LoginItems/Status.app", "KCloudDomainBroker",
                  "local.mochi.statusFixture.helper", binary)
    app = sign(host, "BrokerTest", "local.mochi.statusFixture", binary)
    env = dict(os.environ, CFFIXED_USER_HOME=d, HOME=d)
    assert subprocess.run([helper, "--status-pipe-v1"], stdin=subprocess.DEVNULL, timeout=5, env=env).returncode == 77
    subprocess.run([app], env=env, timeout=40, check=True)
    output = subprocess.check_output([app, "--exit-parent"], env=env, timeout=10, text=True)
    pid = int(output.split()[-1])
    for _ in range(100):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            break
        time.sleep(0.05)
    else:
        raise RuntimeError("orphan helper did not exit on parent EOF")
    print("Unrelated parent rejected, helper exited after authorized parent closed")
