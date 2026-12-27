# Qcc_term

Desktop client for [Qcc_Gateway](https://github.com/qccio/qcc_gateway): manage Linux servers and open web apps over post-quantum encryption (ML-KEM-1024 / ML-DSA-87). **macOS and Windows.**

用后量子加密管理 Linux 服务器的桌面客户端，支持 **macOS 和 Windows**。

- Terminal and files / 终端、文件上传下载、多台服务器分组
- One-click gateway install and upgrade / 一键安装、升级网关
- Gateway settings / 可视化设置：安全概览、端口映射、邮件通报、登录记录
- Open a website through QCC-SSL in your normal browser / 用普通浏览器经 QCC-SSL 打开网站
- Relay / 中转：经另一台服务器连接，例如 IPv4 的电脑管理只有 IPv6 的服务器
- Languages / 多语言：简体中文、繁體中文、English
- Turn SSH off / 关闭 SSH，只留一个入口

## 下载

[Releases](https://github.com/qccio/qcc_term/releases)：Windows 是 zip（解压后运行 `qcc_term.exe`），macOS 是 dmg。Windows 版目前没有代码签名，系统会提示“未知发布者”。下载后请核对 `.sha256`。

代码还没有经过第三方安全审计。重要的服务器请保留服务商的网页控制台作为备用入口。

## 使用

1. 点 + → **部署新 VPS**：输入服务器地址（IPv4 / IPv6 / 域名）和 root 密码。第一次会先创建登录证书，之后自动安装网关、放入公钥并登录。
2. 只能用 SSH 证书登录的服务器：先在服务器上安装网关，再点 + → **添加已安装的服务器**，复制授权命令到服务器执行，把输出的 `qccgw://…` 粘贴回来。
3. 以后只用 Qcc_term 登录，每次输入证书密码。
4. 服务器菜单 → **网关设置**：查看安全状态、升级、设置端口映射和邮件通报。
5. 服务器换了 IP：菜单 → 编辑名称、地址。服务器身份由 adminId 验证，不需要重新部署。

### 中转

电脑只有 IPv4、服务器只有 IPv6，或直连线路很差时，可以经另一台装有 Qcc_Gateway 0.7.0 以上的服务器连接：

1. 中转服务器：网关设置 → 中转 → 选“只允许名单”，加入要使用的证书，保存。
2. 目标服务器：菜单 → 编辑名称、地址 → 连接方式，选这台中转。

登录在加密通道里与目标服务器直接完成，中转只看到密文，也冒充不了目标。目标服务器记录的来源 IP 是中转服务器的 IP。首次部署用的 SSH 不能经中转。

### 经 QCC-SSL 打开网站

普通浏览器不支持 QCC-SSL，由 Qcc_term 在本机提供入口，公网部分全程后量子加密，网站本身不用修改：

```
浏览器 → 127.0.0.1（Qcc_term）══ QCC-SSL ══► Qcc_Gateway → 网站
```

网关设置 → 端口映射 → 添加，然后点“经 QCC-SSL 在浏览器打开”。

## 保存了什么

- 系统安全存储（macOS 钥匙串 / Windows 用户加密存储）：每张证书的密钥种子和公钥。**不保存私钥和密码**，每次登录在内存里派生，签完即擦除。
- 应用数据目录 `qcc_term.json`：服务器名称、分组、地址、端口、adminId、nodeId。
- 备份：加密的登录文件（`.qccbak`）或二维码，恢复时需要登录密码和文件密码。

## 编译

需要 Flutter（stable）和 [qcc_core](https://github.com/qccio/qcc_core)，在 `pubspec.yaml` 里改成它在你电脑上的路径。`packages/xterm` 是修复了 Windows 输入问题的终端组件，已包含在仓库里。

### macOS

```bash
flutter create --platforms=macos --org com.qccio --project-name qcc_term .
rm -f test/widget_test.dart
flutter pub get
flutter run -d macos
```

必须在 Xcode 的 Signing & Capabilities 里选择开发团队，否则系统会拒绝启动。`macos/Runner/*.entitlements` 已包含所需权限；如果被 `flutter create` 改动，用 `git checkout macos/Runner` 恢复。

### Windows

需要：
- Windows 10 / 11（64 位），并打开**开发者模式**（Flutter 插件需要）
- Visual Studio 2022，勾选“使用 C++ 的桌面开发”和可选组件 **C++ ATL**

```powershell
flutter create --platforms=windows --org com.qccio --project-name qcc_term .
Remove-Item test\widget_test.dart -ErrorAction SilentlyContinue
flutter pub get
flutter run -d windows
```

发布版：`flutter build windows --release`，把 `build\windows\x64\runner\Release` 整个目录一起分发，不能只复制 exe。

## 多语言

源码里写中文 `tr('…')`，译文在 `assets/i18n/<语言>.json`，随程序发布，运行时不联网。

```bash
dart run tool/translate.dart --check   # 新增文字后检查英文是否齐全
dart run tool/translate.dart ja th     # 用谷歌翻译生成 / 补齐；不写语言 = 全部 18 种
```

生成的语言包会自动出现在 设置 → 界面语言 里。发布前请人看一遍。

## 发布

网关安装包由发布密钥签名，发布者地址写在 `lib/net/release.dart`，安装和升级前由 Qcc_term 在本机核对。

1. 修改 `pubspec.yaml` 的 `version`，执行 `bash deploy/release.sh` 提交并推送。
2. Mac：`bash deploy/mac_release.sh` 编译、签名、公证，生成 dmg。
3. Windows：`powershell -ExecutionPolicy Bypass -File deploy\windows_release.ps1` 编译并打成 zip。
4. `bash deploy/site_release.sh <dmg> <zip>` 生成网站下载目录 `build/site/download`（第 2 步已自动处理 dmg）。

qcc_core 公开以后，第 1 步会打标签，由 GitHub Actions 编译并发布 Windows 版。

## License

Apache-2.0. `packages/xterm`: MIT ([xterm.dart](https://github.com/TerminalStudio/xterm.dart)).