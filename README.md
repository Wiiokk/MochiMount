<p align="center">
  <img src="docs/images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>Your 123Pan files, right in Finder.</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">Download v1.0</a> ·
  <a href="docs/v1.0.md">Release notes</a> ·
  <a href="CHANGELOG.md">Version history</a> ·
  <a href="LICENSE">MIT</a>
</p>

**English** · [简体中文](docs/i18n/README.zh-Hans.md) · [繁體中文](docs/i18n/README.zh-Hant.md) · [日本語](docs/i18n/README.ja.md) · [한국어](docs/i18n/README.ko.md) · [Deutsch](docs/i18n/README.de.md) · [Français](docs/i18n/README.fr.md) · [Español](docs/i18n/README.es.md) · [Português (Brasil)](docs/i18n/README.pt-BR.md)

Open a cloud file in its usual Mac app. Keep a project on your laptop for the train. Before you put the original away, read the copy back from 123Pan and check that the bytes match.

MochiMount connects **123Pan (123云盘)** to macOS through WebDAV and Apple's File Provider framework. You get one location in Finder, on-demand downloads and a menu bar view of transfers. It runs natively on **Apple silicon with macOS 14 or later**. No Rosetta, kernel driver or separate system daemon is required.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/v1/en-dark.png">
  <img src="docs/images/v1/en-light.png" width="960" alt="MochiMount on macOS showing a sample video upload, two completed downloads and local storage use">
</picture>

## Start with a small folder

1. Download `MochiMount-v1.0-arm64.zip` and `SHA256SUMS.txt` from the [v1.0 release](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0) into the same folder. In Terminal, run the following command from that folder and look for `OK`.

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Unzip the app, move it to `/Applications` or `~/Applications` and open it. **The build uses a local signature and has no Apple notarization.** macOS may block it. If you cannot verify its origin, leave your security settings intact and review the source before building locally.
3. In **Connections**, choose **Get App Password**. On the [123Pan WebDAV page](https://www.123pan.com/thirdPartyMount/?source_page=tool), authorize a test folder with only the permissions you need. Enter the account and **app password** shown there. The default endpoint is `https://webdav.123pan.cn/webdav`. The app password goes into your login Keychain.
4. Choose **Test & Save**, then **My Drive** → **Enable Finder Location**. Approve the extension in Finder if prompted. Open **123云盘** in the sidebar and try copying a small file. Uploading requires write access.

Upgrading an existing Mac? Wait for both transfer queues to settle, quit the old app and replace it in place. Leave the Finder location and Keychain intact. If macOS asks you to authenticate again, choose **Same Folder** only after confirming the account **and** authorized folder still match. Cancel if uncertain.

## Working in Finder

| I want to… | What to do |
| --- | --- |
| Work offline | Control-click a file and choose **Keep Downloaded** or **Keep Until Date…**. Let the download finish before disconnecting. **Stop Keeping Downloaded** returns it to normal cache management. |
| Reclaim space | Use **Remove Local Finder Copies** or Finder’s Remove Download. Check **Local Storage** for recent uploads. By default, the app requests eviction after 24 idle hours. macOS controls the timing. |
| Check a large upload | Open **Transfers** → **Upload Batches**. For a complete project, save a source manifest with **Save Local SHA-256** and run **Batch Check**. |
| Limit accidental changes | Start in **Read-Only Mode**. For writable projects you can opt into **Enable Deletion Protection (7 Days)**. Check **Recently Deleted** for protected items. They use cloud space. |
| Start quietly | In **Settings** enable **Open MochiMount at login** and **Hide main window at login**. **Enable Finder location when MochiMount opens** is a separate option. |

**Deleting a file can remove it from the cloud and other devices.** To save disk space, remove the download. Moving a file across volumes may create a copy while the original keeps syncing. Keep an independent backup of important files.

## Did my upload get there?

- **An empty queue** means there is no known outstanding work in that snapshot. Finder can queue incoming and outgoing changes.
- **Size matched at upload** means the server reported the expected byte count at upload time. **Check Cloud Again** refreshes metadata.
- **Verify Cloud Copy** downloads the whole file again. With the original SHA-256 available, a match can be shown as **Content verified**. Otherwise, compare the returned digest with your original. For a 1 GB file, budget another 1 GB of download traffic.

If the network drops, keep the source file. App downloads can resume when the server confirms the version and range. Retried uploads send the file again. Finder schedules its own operations. Check the destination before retrying an interrupted transfer.

## What changed in 1.0

If About MochiMount still shows build 41, install the current ZIP. When a network peer closes a secure connection without warning, the app now retries the read-only connection check after a delay. Certificate failures and uncertain TLS errors still require review.

**Build 42** separates current Finder work, items that need attention and past events in **Sync Issues**. An incomplete check stays unknown and will be tried again. Old folder links are repaired only when the available identities agree. After checking the source and destination, **Clear** archives a reviewed issue and matching earlier retries. It never turns a refused write into a successful upload.

The app, menu bar, Finder actions and prompts follow the preferred languages in macOS. The nine language options above include both Chinese scripts. English is the fallback. The sidebar location keeps the name **123云盘** across languages.

## Build from source

Use an Apple silicon Mac with a current Swift toolchain, macOS SDK and Python 3.

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

The packaged app is at `dist/v1.0/MochiMount.app`. Run the packaged app to test Finder integration. A standalone Swift executable lacks the bundled extension and language resources.

MochiMount is an independent project. You need WebDAV access from 123Pan. The service controls account permissions and availability. The MIT license permits modification and commercial use with the copyright and permission notices retained.

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [MIT license](LICENSE)
