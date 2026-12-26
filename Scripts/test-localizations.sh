#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 Scripts/check-localizations.py
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/LanguageProbe.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
cp -R Resources/Localization/*.lproj "$app/Resources/"
python3 - "$app/Info.plist" <<'PY'
import pathlib, plistlib, sys
pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(dict(
    CFBundleExecutable="LanguageProbe", CFBundleName="LanguageProbe",
    CFBundleIdentifier="org.mochimount.tests.language", CFBundlePackageType="APPL",
    CFBundleDevelopmentRegion="en")))
PY
swiftc -parse-as-library Sources/KCloudPlus/MochiLanguage.swift Tests/Fixtures/LanguageProbe.swift \
  -o "$app/MacOS/LanguageProbe"
export CFFIXED_USER_HOME="$scratch"
for language in en zh-Hans zh-Hant ja ko de fr es pt-BR; do
    EXPECTED_LANGUAGE="$language" "$app/MacOS/LanguageProbe" -AppleLanguages "(\"$language\")"
done
EXPECTED_LANGUAGE=en "$app/MacOS/LanguageProbe" -AppleLanguages '("fi-FI", "en")'
