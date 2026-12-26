"""Validate the app, Finder action names and optional signed bundle contents."""
import json
import plistlib
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

root = Path(__file__).resolve().parents[1]
catalog = root / "Resources" / "Localization"
languages = {"en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es", "pt-BR"}
slots = re.compile(r"\{\d+\}|%(?:\d+\$)?(?:0?\d+)?[a-zA-Z@%]")
line = re.compile(r'("(?:[^"\\]|\\.)*") = ("(?:[^"\\]|\\.)*");')


def check(condition, message):
    if not condition:
        raise SystemExit(message)


def read(path):
    items = {}
    for number, value in enumerate(path.read_text(encoding="utf-8").split("\n"), 1):
        if not value.strip():
            continue
        match = line.fullmatch(value)
        check(match, f"{path.name} line {number} has invalid syntax")
        key, translation = map(json.loads, match.groups())
        check(key not in items and translation, f"Repeated key or empty value in {path} line {number}")
        check(Counter(slots.findall(key)) == Counter(slots.findall(translation)),
              f"Format placeholders differ in {path} line {number}")
        items[key] = translation
    # macOS must agree with the source parser, including quote and escape handling.
    encoded = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(path)])
    check(items == json.loads(encoded), f"Unexpected property list encoding in {path}")
    return items


def check_resources():
    actual = {d.stem for d in catalog.glob("*.lproj")}
    check(actual == languages, f"Unexpected localization folders {actual ^ languages}")
    original = read(catalog / "zh-Hans.lproj" / "Localizable.strings")
    actions = plistlib.loads((root / "NativeProvider" / "Actions.plist").read_bytes())
    names = {a["NSExtensionFileProviderActionName"] for a in actions}
    check(names <= original.keys(), f"Missing Finder labels {names - original.keys()}")
    for language in sorted(languages):
        folder = catalog / (language + ".lproj")
        labels = read(folder / "Localizable.strings")
        check(labels.keys() == original.keys(), f"Mismatched keys in {language}")
        check(read(folder / "InfoPlist.strings") == {k: labels[k] for k in names},
              f"Incorrect Finder menu labels in {language}")
        if language in {"en", "de", "es", "fr", "ko", "pt-BR"}:
            for key, text in labels.items():
                # The existing Finder domain keeps the same name in every language.
                check(not re.search(r"[\u3400-\u9fff]", text.replace("123云盘", "")),
                      f"Untranslated label in {language} for {key!r}")
    print(f"{len(languages)} languages, {len(original)} messages, {len(names)} Finder actions")


def check_bundle(app):
    for entry in [app, *app.rglob("*")]:
        check(not entry.is_symlink(), f"Unexpected symlink in staged app {entry}")
        mode = entry.stat().st_mode
        required = 0o555 if entry.is_dir() or entry.parent.name == "MacOS" else 0o444
        check(mode & required == required and not mode & 0o022,
              f"Unsafe or unreadable bundle permissions {mode & 0o777:o} on {entry}")
    components = [app] + [p for p in app.rglob("*") if p.suffix in (".app", ".appex", ".xpc")]
    check(len(components) == 4, "Expected app, location helper, File Provider and archive service")
    for component in components:
        contents = component / "Contents"
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        check(info.get("CFBundleDevelopmentRegion") == "en", f"Wrong fallback in {component.name}")
        for source in catalog.glob("*.lproj/*.strings"):
            destination = contents / "Resources" / source.relative_to(catalog)
            check(destination.is_file() and destination.read_bytes() == source.read_bytes(),
                  f"Missing or stale translations in {destination}")
    print(f"Verified localization resources in {len(components)} components")


if __name__ == "__main__":
    check_resources()
    if len(sys.argv) > 1:
        check_bundle(Path(sys.argv[1]))
