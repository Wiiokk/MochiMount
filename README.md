# MochiMount v0.1 · Finder integration and live transfers

This is a historical snapshot of build 5. Use the [current release](https://github.com/Wiiokk/MochiMount/releases/latest) for regular use. The numbered archive keeps the original features and build number. Earlier guides may refer to the original numbering. This package is locally signed and has not been notarized by Apple.

[Current guide in eight languages](https://github.com/Wiiokk/MochiMount#readme) · [MIT license](LICENSE)

## Original notes

MochiMount 把 123 云盘的 WebDAV 授权目录接入 Mac 访达。打开侧边栏中的 **123云盘**，可以直接浏览、上传、改名和删除文件。云端文件先显示为占位文件，打开时下载，也可以提前固定在本机。

**v0.1 · Apple Silicon · macOS 14 或更高版本。** 主程序和两个访达组件均为原生 arm64。界面使用 SwiftUI 和 AppKit，按需下载由 macOS File Provider 管理。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/overview-dark.png">
  <img src="docs/images/overview.png" alt="MochiMount 的我的云盘首页" width="850">
</picture>

## 安装并连接 123 云盘

1. 从本仓库的 Releases 下载 `MochiMount-v0.1-arm64.zip`，解压后将 `MochiMount.app` 放进「应用程序」或当前用户的「应用程序」目录，再打开应用。本试用包采用本地签名，尚未通过 Apple 公证。
2. 打开「连接管理」，点击「获取应用密码」。在 123 云盘选择允许访问的目录与读写权限，将 WebDAV 授权页显示的账号和应用密码填回 MochiMount。默认地址为 `https://webdav.123pan.cn/webdav`，也可以填写服务商为该账号提供的地址。[123 云盘第三方挂载管理](https://www.123pan.com/thirdPartyMount/?source_page=tool)
3. 点击「测试并保存」，回到「我的云盘」点击「启用访达位置」。首次打开访达侧边栏的「123云盘」时，按系统横幅中的「启用」。随后可在这里打开云端文件，或把本机文件拖进去上传。
4. 需要开机使用时，到「偏好设置」选择「登录 Mac 时启动 MochiMount」及「打开 MochiMount 时启用访达位置」。关闭主窗口后，菜单栏仍会显示上传与下载状态。

应用密码存入登录钥匙串。密码轮换后，可在「连接管理」为同一账号重新保存。若 macOS 已锁定钥匙串，或应用签名变化导致旧条目无法读取，界面会提示重新输入 123 应用密码。安装到当前用户的「应用程序」目录即可使用，无需管理员权限、第三方驱动或 Rosetta。系统按需启动访达扩展；包内的注册组件完成请求后退出。

使用早期 KCloud+ WebDAV 卷的用户，请先等待旧传输结束，在访达推出旧卷并退出旧应用，再启用 MochiMount。改名沿用原有技术标识，主应用 Bundle ID 为 `app.kcloudplus.desktop`。在「偏好设置」启用「只读模式」可限制访达和应用内的写入；关闭后，实际可写范围由 123 的授权目录决定。

## 在访达省下本机空间

![访达中的 123云盘位置](docs/images/finder.png)

| 想做什么 | 在访达中的操作 |
| --- | --- |
| 查看文件信息 | 直接浏览占位文件。应用会读取云端文件的字节数、创建时间和修改时间。服务端缺少的值在应用内显示为「—」。 |
| 出门前下载 | 右键文件或文件夹，选择「长期保留」，等下载完成后再断网。 |
| 取消固定 | 右键「取消长期保留」。已经下载的内容仍可打开。 |
| 立即释放本机空间 | 取消自身或上级文件夹的固定，再使用访达的「移除下载」。文件会回到云端占位状态。 |
| 查看传输进度 | 打开仅云端文件会启动下载，把本机文件拷入会启动上传。菜单栏和「传输队列」显示对应的方向与进度。 |

主程序运行时，每 15 分钟检查一次普通下载。默认闲置 24 小时后向系统请求释放，也可在设置中延长到 3 天、7 天或 30 天。已固定的项目继续保留。macOS 会决定实际回收时间，打开中或待同步的文件可能延后释放。「应用离线副本」另提供应用内下载、固定、打开与释放，可在该页管理本机副本。

## 上传与下载

「传输队列」以青铜色和向上箭头标识上传，以青色和向下箭头标识下载。顶部的两条速率曲线使用相同刻度，展示近 30 秒的实际吞吐。活动任务显示实际已传字节，可获知总大小、传输速度时，还会显示百分比和预计剩余时间。上传字节全部发送后会等待服务端确认。单纯打开已经下载好的文件不会产生网络下载任务。

![隔离 WebDAV 服务上同时上传和下载时的传输队列实测画面](docs/images/transfers.png)

## 连接和诊断设置

正常连接时，可选择每 1、3 或 10 分钟检查一次，默认 3 分钟。网络变化和休眠唤醒会触发额外检查，连接中断后自动退避重试。「诊断记录」可以导出文本摘要，内容包括系统和程序版本、访达状态、最近检查、重试时间和错误计数。摘要不包含账号、密码、服务地址、路径或文件名。

## 容量、冲突与标签

- **容量**　「应用文件浏览器」使用 WebDAV 返回的已用和可用空间计算总量。123 缺少配额字段时显示「服务端未提供容量」。也可手动输入独立的开放平台 access token；核对账号后，界面分别显示已用、永久和临时空间。访达所在 APFS 宗卷的信息由 macOS 提供。
- **文件冲突**　新上传先写入临时文件，核对大小后提交文件名。编辑时遇到云端并发修改，会保留本地更改或生成冲突副本。保护旧版本的校验可能增加下载流量。应用内上传失败后，可在「传输队列」按原名或更名重试。
- **Finder 元数据**　颜色标签及支持的文件夹图标随项目标识保存在这台 Mac。含非空资源分支的文件会提示先压缩再上传。单个目录的 WebDAV 元数据响应上限为 32 MiB。

## 构建与验证

在 Apple Silicon Mac 上安装 Swift 工具链与 macOS SDK。原生集成测试还需要 Python 3 和系统自带的 Apache WebDAV 模块。

```sh
./Scripts/test.sh
python3 Tests/NativeProvider/test_writes.py
./Scripts/build-app.sh
```

构建产物为 `dist/v0.1/MochiMount.app` 和 `dist/MochiMount-v0.1-arm64.zip`。首版的真实访达上传、离线读取、扩展重启和模拟回归结果见 [v0.1 验收记录](docs/v0.1-验收记录.md)。
