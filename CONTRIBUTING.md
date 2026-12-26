# Contributing to MochiMount

A useful report can be as small as a filename made of two emoji, the Finder action you used and the result you expected. Please use invented file names and the smallest disposable folder that shows the issue. For a possible security or data loss problem, follow [SECURITY.md](SECURITY.md).

## Build a local copy

Use an Apple silicon Mac running macOS 14 or later. Install a recent Apple Swift toolchain with Swift Testing, a matching macOS SDK, Git and Python 3. In a checkout, run the following commands.

```sh
xcrun swift --version
xcrun --show-sdk-version
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

The default build is locally signed. The script checks the linked SDK and packaged locale tables, embeds the helper and extensions, verifies the signature, then writes an app and an arm64 ZIP under `dist/`. The standalone command-line executable cannot test Finder integration.

Use a separate macOS test account for live Finder testing. A development build uses the same bundle identifiers as the release. Running two copies can confuse extension selection. Avoid connecting to a production folder, changing an existing domain or clearing the system File Provider database.

## Code map

| Directory | Responsibility |
| --- | --- |
| `Sources/KCloudPlus` | SwiftUI workspace, menu bar, WebDAV operations, persistent records and shared models |
| `NativeBroker` | Finder location registration, status checks and communication with the main app |
| `NativeProvider` | File Provider extension, enumeration, downloads, writes, conflict handling and protected items |
| `NativeArchive` | XPC service for optional Bandizip actions |
| `Resources/Localization` | App messages and Finder action names for each locale |
| `Tests` | Swift tests, isolated protocol fixtures and native component checks |
| `Helper` | Historical WebDAV relay. The current app build does not include it. |

Some identifiers retain the early KCloudPlus name. Keep them stable to preserve access to the existing Finder location, login items and settings.

## Test the changed behavior

Run the Swift and localization tests above. For changes to Finder, the status service, recovery or remote writes, run the native checks as well. They use local fixtures, temporary directories and the macOS Apache WebDAV modules.

```sh
python3 Tests/NativeProvider/test_status_broker.py
python3 Tests/NativeProvider/test_upload_origin.py
python3 Tests/NativeProvider/test_tls_probes.py
python3 Tests/NativeProvider/test_writes.py
bash Scripts/test-working-set.sh
```

For file operations, include a failing scenario and a recovery test. Check collisions, interruptions, stale identities, read-only access and what happens after a relaunch. An incomplete listing must preserve uncertainty. Keep the user's original available until the destination has been verified. Keep archiving an issue separate from changing cloud data.

## Translations and UI

1. Add new interface text through `tr(…)` in Swift. Reuse a stable template for interpolated values. Keep remote paths, filenames, passwords and persistent identifiers outside translation keys.
2. Update each `Localizable.strings` file. Preserve the set of slots such as `{0}` and `{1}`. They may be reordered. For templates with a singular form, keep the `#one` key in every catalog. A Finder action name must also match its entry in `InfoPlist.strings`.
3. Run `bash Scripts/test-localizations.sh`. The probe uses a throwaway bundle. It checks lookup, fallback and literal filenames containing placeholder characters.
4. Try light and dark appearances, a narrow window, long filenames and larger text. Test a full sentence in context. Check Finder actions and the menu bar alongside the main window.
5. When changing a displayed control, review the corresponding setup guides in [the README](README.md) and [docs/i18n](docs/i18n).

## Send a change

Describe the user-visible outcome, files affected and checks you actually ran. Call out migrations, added network access, compatibility changes and any untested macOS versions. Share only redacted screenshots with sample files. Keep local builds, logs, credentials and signing material out of Git. Contributions are distributed under the project’s [MIT license](LICENSE).
