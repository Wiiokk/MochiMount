# Version history

**[v1.0 · Build 42](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0)** adds automatic recovery from an interrupted secure connection check, clearer Finder status, safer recovery for local records, precise handling of repeated refused folder operations and a system-language interface. [Read the release notes](docs/v1.0.md).

## Numbering

Build numbers identify the sequence even when a label was reused before the project was public. The current labels run from v0.1 to v1.0. The original v1.0 was build 29, now v0.9. The original v1.1 was build 38, now v0.9.5. Build 41 was the first public package. Build 42 is the current v1.0 package. Gaps in build and patch numbers include development builds that were never published as releases.

| Current release | Build | First published (UTC) | Original source tag | Highlights |
| --- | ---: | --- | --- | --- |
| [v1.0](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0) | 42 | 2026-12-26 | [Build 41](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v1.0-build41) | Finder health, recovery after a dropped secure connection and nine locales |
| [v0.9.5](https://github.com/Wiiokk/MochiMount/releases/tag/v0.9.5) | 38 | 2026-12-26 | [v1.1](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v1.1) | Finder links and menu bar mode |
| [v0.9.4](https://github.com/Wiiokk/MochiMount/releases/tag/v0.9.4) | 35 | 2026-12-26 | [v1.0.4](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v1.0.4) | Smaller workspace and safer writes |
| [v0.9](https://github.com/Wiiokk/MochiMount/releases/tag/v0.9) | 29 | 2026-12-12 | [v1.0](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v1.0) | Home and transfer recovery |
| [v0.8](https://github.com/Wiiokk/MochiMount/releases/tag/v0.8) | 23 | 2026-12-12 | [v0.9](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.9) | Batch checks and version history |
| [v0.7](https://github.com/Wiiokk/MochiMount/releases/tag/v0.7) | 22 | 2026-12-12 | [v0.8](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.8) | Write protection and verification |
| [v0.6](https://github.com/Wiiokk/MochiMount/releases/tag/v0.6) | 21 | 2026-12-11 | [v0.7](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.7) | Folder updates and recovery |
| [v0.5](https://github.com/Wiiokk/MochiMount/releases/tag/v0.5) | 20 | 2026-12-03 | [v0.6](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.6) | Verified transfers and resumable downloads |
| [v0.4.2](https://github.com/Wiiokk/MochiMount/releases/tag/v0.4.2) | 18 | 2026-12-02 | [v0.5.2](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.5.2) | Quiet login and receipts |
| [v0.4.1](https://github.com/Wiiokk/MochiMount/releases/tag/v0.4.1) | 17 | 2026-12-02 | [v0.5.1](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.5.1) | Consistent windows |
| [v0.4](https://github.com/Wiiokk/MochiMount/releases/tag/v0.4) | 16 | 2026-12-02 | [v0.5](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.5) | Finder drop tray |
| [v0.3](https://github.com/Wiiokk/MochiMount/releases/tag/v0.3) | 14 | 2026-12-02 | [v0.4](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.4) | Bandizip actions |
| [v0.2.2](https://github.com/Wiiokk/MochiMount/releases/tag/v0.2.2) | 10 | 2026-11-30 | [v0.3.2](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.3.2) | Native controls and motion |
| [v0.2.1](https://github.com/Wiiokk/MochiMount/releases/tag/v0.2.1) | 9 | 2026-11-30 | [v0.3.1](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.3.1) | Window appearance |
| [v0.2](https://github.com/Wiiokk/MochiMount/releases/tag/v0.2) | 8 | 2026-11-30 | [v0.3](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.3) | Storage and issue management |
| [v0.1](https://github.com/Wiiokk/MochiMount/releases/tag/v0.1) | 5 | 2026-11-23 | [v0.1](https://github.com/Wiiokk/MochiMount/tree/archive/20261226/v0.1) | Finder integration and live transfers |

## Historical downloads

Each historical release links to a repackaged source snapshot based on the original commit. Changes are limited to version metadata, packaging, license and introductory documentation. Original source tags remain under `archive/20261226/`. Their documentation describes the original numbering. Some old screenshots and test notes predate the public names.

The rebuilt packages have new checksums. Match a ZIP against the `SHA256SUMS.txt` from the same release. The multilingual interface was introduced in build 41. Build 42 adds automatic retries for secure connections that closed without warning. Older versions are for reference and may be unable to read newer state.
