#!/bin/bash
set -euo pipefail
signing_identity="${MOCHIMOUNT_SIGNING_IDENTITY:-${KCLOUD_SIGNING_IDENTITY:--}}"
cd "$(dirname "$0")/.."

name="MochiMount"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
version_dir="dist/v$version"
archive="$name-v$version-arm64.zip"
for asset in Resources/AppIcon.icns Resources/MochiMark.png Resources/MochiMenuTemplate.pdf; do
    if [[ ! -s "$asset" ]]; then
        echo "缺少发行图标资源：$asset" >&2
        exit 1
    fi
done

sdk_path="$(xcrun --show-sdk-path)"
sdk_version="$(xcrun --show-sdk-version)"
# Swift Build with the Command Line Tools can record the deployment target
# as the SDK version, which makes macOS use the legacy window appearance.
swift_build=(xcrun swift build --build-system native --sdk "$sdk_path" -c release --arch arm64
    -Xswiftc -file-prefix-map -Xswiftc "$PWD=/MochiMount")
"${swift_build[@]}" --product "$name"
binary_dir="$("${swift_build[@]}" --show-bin-path)"
linked_sdk="$(xcrun vtool -show-build "$binary_dir/$name" | awk '$1 == "sdk" { print $2 }')"
if [[ "$linked_sdk" != "$sdk_version" ]]; then
    echo "主程序的链接 SDK 为 ${linked_sdk:-未知}，预期为 $sdk_version。请检查构建设置。" >&2
    exit 1
fi
mkdir -p "$version_dir"
stage_dir="$(mktemp -d 'dist/.mochimount-package.XXXXXXXX')"
stage_dir="$(cd "$stage_dir" && pwd)"
trap 'rm -rf "$stage_dir"' EXIT
app="$stage_dir/$name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary_dir/$name" "$app/Contents/MacOS/$name"
xcrun strip -S "$app/Contents/MacOS/$name"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/{AppIcon.icns,MochiMark.png,MochiMenuTemplate.pdf,VolumeFolder.png,container-migration.plist} "$app/Contents/Resources/"
cp -R Resources/Localization/*.lproj "$app/Contents/Resources/"
cp LICENSE "$app/Contents/Resources/LICENSE.txt"
bash Scripts/embed-native-provider.sh "$app"
codesign --force --sign "$signing_identity" --timestamp=none --entitlements Resources/KCloudPlus.entitlements "$app"
# A private checkout can give copied .lproj directories mode 0700. Normalize
# only the staged bundle so all accounts on the Mac can read its resources.
chmod -R a+rX,go-w "$app"
python3 Scripts/check-localizations.py "$app"
codesign --verify --deep --strict "$app"
for executable in "$app/Contents/MacOS/$name" \
                  "$app/Contents/Library/LoginItems/123云盘.app/Contents/MacOS/KCloudDomainBroker" \
                  "$app/Contents/Library/LoginItems/123云盘.app/Contents/PlugIns/KCloudProvider.appex/Contents/MacOS/KCloudProvider"; do
    test "$(lipo -archs "$executable")" = arm64
done
ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$stage_dir/$archive"
unzip -tq "$stage_dir/$archive" >/dev/null

version_app="$version_dir/$name.app"
if [[ -d "$version_app" ]]; then
    if /usr/sbin/lsof -t +D "$version_app" >/dev/null 2>&1; then
        echo "此版本仍在使用，请退出该版本后重新打包。" >&2
        exit 1
    fi
    mv "$version_app" "$stage_dir/previous-version.app"
fi
if ! mv "$app" "$version_app"; then
    if [[ -d "$stage_dir/previous-version.app" ]]; then mv "$stage_dir/previous-version.app" "$version_app"; fi
    exit 1
fi
mv -f "$stage_dir/$archive" "dist/$archive"
echo "$version_app"
echo "dist/$archive"
