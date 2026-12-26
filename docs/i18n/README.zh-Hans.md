<p align="center">
  <img src="../images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>在访达里直接使用 123 云盘。</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">下载 v1.0</a> ·
  <a href="../v1.0.md">更新说明</a> ·
  <a href="../../CHANGELOG.md">版本沿革</a> ·
  <a href="../../LICENSE">MIT</a>
</p>

[English](../../README.md) · **简体中文** · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Português (Brasil)](README.pt-BR.md)

用熟悉的 Mac 应用打开云端文件，出门前把整个项目留在本机。重要文件上传后，还能从云端完整读回一次，确认内容与原件一致。

MochiMount 通过 WebDAV 和 Apple 的 File Provider 框架，在访达侧边栏提供一个 **123云盘** 入口。文件按需下载，菜单栏随时可看传输进度。适用于搭载 **Apple 芯片、运行 macOS 14 或更高版本** 的 Mac，无需 Rosetta、内核驱动或额外的系统守护程序。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../images/v1/zh-Hans-dark.png">
  <img src="../images/v1/zh-Hans-light.png" width="960" alt="MochiMount 浅色或深色界面，演示一个正在上传的视频、两条已完成的下载和本机空间占用">
</picture>

## 第一次使用，先试一个小文件夹

1. 在 [v1.0 下载页](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0)把 `MochiMount-v1.0-arm64.zip` 和 `SHA256SUMS.txt` 下载到同一个文件夹。用终端进入该目录，执行以下命令，确认结果为 `OK`。

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. 解压后，将应用移入 `/Applications` 或 `~/Applications` 再打开。**安装包采用本地签名，尚未通过 Apple 公证。** macOS 可能拦截打开。来源不明时请保留系统安全设置，先检查源码，再决定是否自行构建。
3. 打开「连接管理」→「获取应用密码」，在 [123 云盘第三方挂载管理](https://www.123pan.com/thirdPartyMount/?source_page=tool)只授权所需目录和权限，填回授权页面显示的账号和**应用密码**。默认地址是 `https://webdav.123pan.cn/webdav`，应用密码保存在登录钥匙串中。
4. 点击「测试并保存」，再到「我的云盘」点击「启用访达位置」。按访达提示启用扩展，从侧边栏打开 **123云盘**，复制一个小文件试试。上传需要写入权限。

从旧版升级时，先等应用和访达的传输都结束，再退出旧版并原位替换。保留访达位置和钥匙串。如果系统要求重新授权，请核对账号和授权文件夹，两者都一致时才能选「仍是原目录」。不确定就取消。

## 在访达里使用

| 要做什么 | 怎么做 |
| --- | --- |
| 离线使用 | 右键选择「长期保留」或「保留到指定日期…」，等下载完成再断网。「取消长期保留」后，文件重新按普通缓存策略管理。 |
| 释放磁盘空间 | 选择「释放访达本地副本」或系统的「移除下载」。「本机存储」里可以查看最近上传的项目。默认闲置 24 小时后申请释放临时下载，具体回收时间由 macOS 决定。 |
| 核对整个项目 | 从「传输队列」→「上传批次」查看进度。投递文件夹时勾选「保存本机 SHA-256」，保留源清单，之后可以做「整包核对」。 |
| 防止误改 | 可先开启「只读模式」。可写目录可单独选择「开启删除保护（7 天）」。受保护的文件可在「最近删除」查看，保留期间占用云端空间。 |
| 登录时安静启动 | 在「偏好设置」开启「登录 Mac 时启动 MochiMount」和「登录时隐藏主窗口」。「打开 MochiMount 时启用访达位置」可单独设置。 |

**删除文件可能同步到云端及其他设备。** 只想腾出磁盘空间时，用「移除下载」。跨磁盘拖动可能只复制一份，留在原位置的文件还会继续同步。重要资料请另存一份独立备份。

## 怎么知道上传成功了

- **队列为空**仅表示本次检查没有发现待办。访达可能同时有来自云端和发往云端的操作。
- 「上传时大小一致」表示服务端在上传时返回的字节数符合预期。「重新核对云端」会刷新元数据。
- 「验证云端副本」会重新下载完整文件。有本机原件的 SHA-256 且比对一致时，才能显示「内容已验证」。没有原始指纹时，可把读回的摘要与原件手动对照。验证 1 GB 文件需要额外下载约 1 GB。

断网后请保留原件。应用内下载只有在服务端能确认文件版本和分段范围时才会续传。上传重试会重新发送文件。访达自行调度传输，中断后请先核对目标目录再重试。

## 1.0 的变化

如果「关于 MochiMount」仍显示构建 41，请下载当前安装包。确认安全连接被对端提前关闭时，应用会等待片刻，自动重新检查连接。检查只读取目录信息。证书错误及原因不明的 TLS 失败仍需手动核对。

**构建 42** 在「同步问题」中分开显示访达当前队列、需要核对的项目与历史记录。检查不完整时保留未知状态并自动复查。旧目录的身份信息互相吻合时才修复关联。核对原件和目标目录后，点「清除」可归档所选问题及匹配的早期重试。被拒绝的写入不会因此变成上传成功。

主程序、菜单栏、访达操作和提示跟随 macOS 首选语言。上方提供 9 种语言选项，包含简体中文和繁体中文。未匹配到支持的语言时使用英语。访达入口名称始终为 **123云盘**。

[中文进阶手册](../guide.zh-Hans.md)涵盖备份、版本恢复、缓存、传输策略和故障排查。

## 从源码构建

在 Apple 芯片 Mac 上准备近期的 Swift 工具链、macOS SDK 和 Python 3。

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

打包产物位于 `dist/v1.0/MochiMount.app`。验证访达集成请运行完整应用包。单独启动 Swift 可执行文件无法加载内嵌扩展与语言资源。

MochiMount 是独立开源项目，需要你的 123 云盘账号具有 WebDAV 访问权限。服务可用性及权限由 123 云盘决定。MIT 许可证允许修改与商用，须保留版权及许可声明。

[参与开发](../../CONTRIBUTING.md) · [安全问题反馈](../../SECURITY.md) · [MIT 许可证](../../LICENSE)
