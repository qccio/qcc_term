# Qcc_term

Desktop client for [Qcc_Gateway](https://github.com/qccio/qcc_gateway): terminal and files on your Linux servers over post-quantum encryption (ML-KEM-1024 / ML-DSA-87). macOS and Windows.

用后量子加密管理 Linux 服务器的桌面客户端：终端、文件、多台 VPS 分组。

## 使用
1. 点 + → **部署新 VPS**：输入 IP 和 root 密码。第一次会先生成密钥对；之后自动安装网关、上传公钥、登录，并提示更换 root 密码。
2. 以后只用 Qcc_term 登录，每次输入登录密码。SSH 可以在服务器的菜单里关闭。
3. 手工安装的服务器：设置 → 证书 → 导出公钥文件，放到服务器执行 `qccgw add`；再点 + → 添加已安装的服务器，粘贴 `qccgw info` 的输出。

4. 每台服务器可以用不同的登录证书：服务器菜单 → 更换登录证书。新公钥自动放到服务器，用新证书登录成功后才会切换。
5. 服务器换了 IP（包括动态 IPv6）：服务器菜单 → 编辑名称、地址。不需要重新部署，服务器身份由 adminId 验证。地址可以是 IPv4、IPv6 或域名。

## 保存了什么
- 系统钥匙串：每张证书的密钥种子和公钥。**不保存私钥和登录密码**，每次登录在内存里派生，签完即擦除。
- 应用支持目录 `qcc_term.json`：服务器名称、分组、IP、端口、adminId、nodeId。
- 备份：加密的登录文件（`.qccbak`）或二维码，恢复时需要登录密码和文件密码。

## 编译
需要 Flutter 和 [qcc_core](https://github.com/qccio/qcc_core)（在 `pubspec.yaml` 里修改它的路径）。
```bash
flutter create --platforms=macos,windows --org com.qccio --project-name qcc_term .
rm test/widget_test.dart
flutter run -d macos
```
macOS：`macos/Runner/*.entitlements` 已包含所需权限；必须在 Xcode 的 Signing & Capabilities 里选择开发团队，否则系统会拒绝启动。

## License
Apache-2.0
