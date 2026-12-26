#!/bin/bash
set -euo pipefail
signing_identity="${MOCHIMOUNT_SIGNING_IDENTITY:-${KCLOUD_SIGNING_IDENTITY:--}}"
app="$1"
case "$app" in /*) ;; *) app="$PWD/$app" ;; esac
cd "$(dirname "$0")/.."
broker="$app/Contents/Library/LoginItems/123云盘.app"
extension="$broker/Contents/PlugIns/KCloudProvider.appex"
archive_service="$extension/Contents/XPCServices/ArchiveLaunch.xpc"
mkdir -p "$broker/Contents/MacOS" "$extension/Contents/MacOS" "$archive_service/Contents/MacOS"
python3 - "$extension" "$app" "$broker" <<'PY'
import pathlib, plistlib, shutil, sys
dest=pathlib.Path(sys.argv[1]); app=pathlib.Path(sys.argv[2])
host=plistlib.loads((app/'Contents/Info.plist').read_bytes())
broker=pathlib.Path(sys.argv[3])
broker_identifier=host['CFBundleIdentifier']+'.location'
broker_info={'CFBundleDevelopmentRegion':'en','CFBundleDisplayName':'123云盘','CFBundleName':'123云盘','CFBundleExecutable':'KCloudDomainBroker','CFBundleIdentifier':broker_identifier,'CFBundlePackageType':'APPL','CFBundleVersion':host['CFBundleVersion'],'CFBundleShortVersionString':host['CFBundleShortVersionString'],'CFBundleInfoDictionaryVersion':'6.0','LSMinimumSystemVersion':'14.0','LSUIElement':True}
broker_info['MochiStatusPipeVersion']=1
icon=app/'Contents/Resources/AppIcon.icns'
if icon.is_file():
    resources=broker/'Contents/Resources'
    resources.mkdir(exist_ok=True)
    shutil.copy2(icon,resources/'AppIcon.icns')
    broker_info['CFBundleIconFile']='AppIcon.icns'
(broker/'Contents/Info.plist').write_bytes(plistlib.dumps(broker_info))
extension={'NSExtensionPointIdentifier':'com.apple.fileprovider-nonui','NSExtensionPrincipalClass':'KCloudProviderExtension','NSExtensionFileProviderSupportsEnumeration':True}
actions=pathlib.Path('NativeProvider/Actions.plist')
if actions.is_file(): extension['NSExtensionFileProviderActions']=plistlib.loads(actions.read_bytes())
info={'CFBundleDevelopmentRegion':'en','CFBundleDisplayName':'123云盘','CFBundleName':'123云盘','CFBundleExecutable':'KCloudProvider','CFBundleIdentifier':broker_identifier+'.provider','CFBundlePackageType':'XPC!','CFBundleVersion':host['CFBundleVersion'],'CFBundleShortVersionString':host['CFBundleShortVersionString'],'CFBundleInfoDictionaryVersion':'6.0','LSMinimumSystemVersion':'14.0','NSExtension':extension}
# Finder's Locations sidebar reads its symbol from the extension, not the host icon.
info['CFBundleIcons']={'CFBundlePrimaryIcon':{'CFBundleSymbolName':'externaldrive.badge.icloud'}}
(dest/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
archive_info = {
    'CFBundleDevelopmentRegion': 'en',
    'CFBundleIdentifier': info['CFBundleIdentifier'] + '.bandizip',
    'CFBundleExecutable': 'ArchiveLaunch', 'CFBundleName': 'MochiMount Bandizip',
    'CFBundleShortVersionString': host['CFBundleShortVersionString'],
    'CFBundleVersion': host['CFBundleVersion'], 'CFBundlePackageType': 'XPC!',
    'LSMinimumSystemVersion': '14.0', 'XPCService': {'ServiceType': 'Application'},
}
(dest/'Contents/XPCServices/ArchiveLaunch.xpc/Contents/Info.plist').write_bytes(plistlib.dumps(archive_info))
PY
for component in "$broker" "$extension" "$archive_service"; do
    mkdir -p "$component/Contents/Resources"
    cp -R Resources/Localization/*.lproj "$component/Contents/Resources/"
done
shared=Sources/KCloudPlus
swiftc -swift-version 5 -target arm64-apple-macos14.0 -O -parse-as-library -module-name MochiMountArchiveLaunch \
    "$shared/MochiLanguage.swift" "$shared/NativeProviderBridge.swift" NativeProvider/BandizipLauncher.swift \
    NativeArchive/Main.swift -o "$archive_service/Contents/MacOS/ArchiveLaunch"
codesign --force --sign "$signing_identity" --timestamp=none --options runtime "$archive_service"
test "$(lipo -archs "$archive_service/Contents/MacOS/ArchiveLaunch")" = arm64
swiftc -swift-version 5 -target arm64-apple-macos14.0 -O -application-extension -parse-as-library -module-name KCloudFileProvider \
    -Xlinker -e -Xlinker _NSExtensionMain \
    "$shared"/{MochiLanguage,CacheDiskUsage,FinderTrash,FinderOfflineReadiness,UploadEvidence,NativeProviderBridge,NativeProviderVault,QuietKeychain,DAVSharedTypes,DAVFiles,DAVProbe,Pan123WebDAV,LocalCacheDownload,ManagedUpload,ProviderDAVWrites,ProviderRecovery,NativeRetentionStore}.swift \
    NativeProvider/*.swift -o "$extension/Contents/MacOS/KCloudProvider"
codesign --force --sign "$signing_identity" --timestamp=none --entitlements NativeProvider/NativeProvider.entitlements "$extension"
codesign --verify --strict "$extension"
swiftc -swift-version 5 -target arm64-apple-macos14.0 -O -parse-as-library -module-name KCloudDomainBroker \
    "$shared"/{MochiLanguage,CacheDiskUsage,FinderTrash,FinderOfflineReadiness,UploadEvidence,NativeBrokerProtocol,NativeProviderBridge,NativeProviderVault,QuietKeychain,DAVProbe}.swift \
    NativeBroker/*.swift -o "$broker/Contents/MacOS/KCloudDomainBroker"
codesign --force --sign "$signing_identity" --timestamp=none --entitlements NativeBroker/Broker.entitlements "$broker"
codesign --verify --deep --strict "$broker"
