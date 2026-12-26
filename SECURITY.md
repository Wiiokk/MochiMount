# Security and data safety

## Report privately

Please use [Report a vulnerability](https://github.com/Wiiokk/MochiMount/security/advisories/new) for a suspected credential leak, unauthorized access, destructive operation or other sensitive finding. GitHub describes the [private reporting process](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/report-a-vulnerability/privately-reporting-a-security-vulnerability). If the form is unavailable, open a public issue asking for a private contact channel and omit the details.

Include the app version and build, macOS version, the component involved and steps using disposable files. Describe the expected behavior and the actual effect. For a data loss report, mention which copies you can still verify. Do not include passwords, authorization headers, account IDs, client tokens, Keychain items, user directories, file contents or raw logs, even in a private report.

Maintenance focuses on the latest [published build](https://github.com/Wiiokk/MochiMount/releases/latest). Older builds and archived tags are for historical reference.

## Protect your files

- Grant WebDAV access to the smallest useful folder. Begin with read-only access when possible. Revoke exposed app passwords at the provider and issue new ones. Confirm the authorized folder before reconnecting.
- The login Keychain stores the WebDAV app password. Local indexes, transfer history and cached files can contain sensitive names or content. Treat the app’s data directory, offline library, exported settings and diagnostic material as private.
- If a write or deletion is uncertain, preserve independent copies. Stop making changes to that destination while you check the remote file and local original. Avoid removing the Finder location, resetting a system database or deleting application state as a troubleshooting step.
- A size match, upload progress of 100%, or empty queue alone cannot verify content. Read the file back and compare its SHA-256 with an independently retained original.
- Deletion protection is optional and scoped. Other apps, the provider website and other devices can change your files. Keep separate backups.

## Check a release

Download the ZIP and `SHA256SUMS.txt` from the same release. In that directory, run `shasum -a 256 -c SHA256SUMS.txt`. The checksum checks the bytes against the published file. Both assets come from the same channel. These builds use a local signature and have no Apple notarization. When uncertain, leave system protections enabled and review the [source and build process](CONTRIBUTING.md).
