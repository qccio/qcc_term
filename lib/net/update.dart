import 'dart:io';

import '../i18n/text.dart';
import 'conn.dart';
import 'deploy.dart';
import 'qssl.dart';
import 'release.dart';

/// 网关升级：客户端查最新版本号，服务器自己下载、核对哈希、安装；新版本自检失败会自动退回旧版本。
class GatewayUpdate {
  static String? _latest;
  static DateTime _at = DateTime(2000);

  /// 最新正式版本号；连不上 GitHub 返回 null。结果缓存 1 小时。
  static Future<String?> latest({bool force = false}) async {
    if (!force && _latest != null && DateTime.now().difference(_at).inMinutes < 60) return _latest;
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final q = await c.getUrl(Uri.parse('$releaseUrl/latest'))..followRedirects = false;
      final r = await q.close().timeout(const Duration(seconds: 15));
      await r.drain<void>();
      final m = RegExp(r'/releases/tag/v(\d{1,4}\.\d{1,4}\.\d{1,4})$').firstMatch(r.headers.value('location') ?? '');
      if (m != null) {
        _latest = m.group(1);
        _at = DateTime.now();
      }
    } catch (_) {
      // 离线时不提示升级
    } finally {
      c.close(force: true);
    }
    return _latest;
  }

  /// a 比 b 新
  static bool newer(String a, String b) {
    List<int> p(String s) => [for (final x in s.split('.')) int.tryParse(x) ?? 0];
    final x = p(a), y = p(b);
    for (var i = 0; i < 3; i++) {
      final m = i < x.length ? x[i] : 0, n = i < y.length ? y[i] : 0;
      if (m != n) return m > n;
    }
    return false;
  }

  static Future<String> installed(GwConn c) async {
    final (_, v) = await runRoot(c, 'cat /opt/qccgateway/current/VERSION');
    return RegExp(r'^\d+\.\d+\.\d+$').hasMatch(v) ? v : '0.0.0';
  }

  static const _unit = 'qcc-gateway-upgrade';

  /// 开始升级。由 systemd 单独执行，终端和连接断开都不影响它。
  static Future<void> start(GwConn c, String version) async {
    if (!RegExp(r'^\d{1,4}\.\d{1,4}\.\d{1,4}$').hasMatch(version)) throw ArgumentError(version);
    final String script;
    if (releaseAddress.isEmpty) {
      final get = '$releaseUrl/download/v$version/get.sh';
      script = 'T=\$(mktemp -d); if command -v curl >/dev/null; then curl -fsSL -o \$T/get.sh $get; else wget -qO \$T/get.sh $get; fi && sh \$T/get.sh; R=\$?; rm -rf \$T; exit \$R';
    } else {
      // 签名在本机核对：0.6.0 及更早的网关没有内置发布者地址，自己验不了。服务器只需核对哈希
      final (_, m) = await runRoot(c, 'uname -m');
      final arch = const {'x86_64': 'x64', 'amd64': 'x64', 'aarch64': 'aarch64', 'arm64': 'aarch64'}[m.trim()];
      if (arch == null) throw GwError(GwError.badMessage, tr('不支持的处理器 {0}', [m]));
      final i = await ReleaseInfo.latest(arch);
      if (i.version != version) throw GwError(GwError.badMessage, tr('签名文件的版本是 {0}，与要安装的 {1} 不一致', [i.version, version]));
      script = installScript(i);
    }
    final (rc, out) = await runRoot(c, "systemctl reset-failed $_unit 2>/dev/null; systemd-run --quiet --unit=$_unit --property=Type=exec /bin/sh -c '$script'");
    if (rc != 0) throw GwError(GwError.io, out.contains('already') ? tr('服务器正在升级，请稍等') : tr('无法开始升级：{0}', [out]));
  }

  /// 在服务器上下载、核对哈希、安装。放在单引号里执行，所以内容不能含单引号；各项都已由 [ReleaseInfo.verify] 限定字符。
  static String installScript(ReleaseInfo i, [String? url]) {
    final u = url ?? i.url;
    return 'T=\$(mktemp -d); cd \$T && if command -v curl >/dev/null; then curl -fsSL -o p.tgz $u; else wget -qO p.tgz $u; fi && echo "${i.sha256}  p.tgz" | sha256sum -c --quiet && tar xzf p.tgz && sh qcc_gateway/install.sh; R=\$?; cd /; rm -rf \$T; exit \$R';
  }

  /// （状态, 最近的日志）。状态：active / inactive / failed
  static Future<(String, String)> progress(GwConn c) async {
    final (_, out) = await runRoot(c, "systemctl is-active $_unit; journalctl -u $_unit -n 12 --no-pager -o cat 2>/dev/null | grep -v '^\\(Started\\|Starting\\|$_unit\\)'");
    final i = out.indexOf('\n');
    return i < 0 ? (out.trim(), '') : (out.substring(0, i).trim(), out.substring(i + 1).trim());
  }
}
