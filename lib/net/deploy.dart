import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:pointycastle/digests/sha256.dart';

import '../i18n/text.dart';
import 'client.dart';
import 'conn.dart';
import 'qssl.dart';
import 'release.dart';

/// 用传统 SSH（root + 密码）在新服务器上安装网关。只在部署时使用一次：
///   连接 → 核对主机指纹 → 取得安装包（官方包：本机核对发布签名后由服务器下载；或上传本机文件）→ 核对 SHA-256 → 上传公钥文件 → 执行 install.sh→ 取回 adminId / nodeId。
/// SSH 不抗量子，所以不经过它传送任何长期秘密；root 密码应在部署后通过 QCC-SSL 更换（[changePassword]）。
class SshDeployer {
  static final _host = RegExp(r'^[0-9A-Za-z.:-]{1,253}$');

  static Future<ServerLink> run({
    required String host,
    required int sshPort,
    required String password,
    required String keyFile, // 公钥文件内容
    required String keyName,
    required int port,
    File? package,
    required Future<bool> Function(String keyType, String fingerprint) trust,
    required void Function(String line) log,
    void Function(int sent, int total)? progress,
  }) async {
    if (!_host.hasMatch(host) || host.startsWith('-')) throw GwError(GwError.badMessage, tr('IP 格式不正确'));
    final n = keyName.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '').replaceFirst(RegExp(r'^-+'), ''), key = '${n.isEmpty ? 'qcc_term' : n}.dsapublic';
    log(tr('连接 {0}:{1} …', [host.contains(':') ? '[$host]' : host, sshPort]));
    final SSHSocket sock;
    try {
      sock = await SSHSocket.connect(host, sshPort, timeout: const Duration(seconds: 15));
    } on SocketException catch (e) {
      throw GwError(0, tr('连不上服务器的 SSH 端口 {0}（{1}）', [sshPort, e.osError?.message ?? e.message]));
    }
    var refused = false;
    final c = SSHClient(
      sock,
      username: 'root',
      onVerifyHostKey: (type, fp) async {
        final ok = await trust(type, utf8.decode(fp));
        refused = !ok;
        return ok;
      },
      onPasswordRequest: () => password,
      onUserInfoRequest: (r) => [for (final _ in r.prompts) password],
    ); // 部分服务器只开键盘交互方式
    unawaited(c.done.then((_) {}, onError: (_) {}));
    try {
      await c.authenticated;
      log(tr('已登录'));
      final dir = (await _exec(c, 'umask 077; mktemp -d /tmp/qccgw.XXXXXXXX', (_) {})).trim();
      if (!RegExp(r'^/tmp/qccgw\.[A-Za-z0-9]{8}$').hasMatch(dir)) throw GwError(GwError.io, tr('无法创建临时目录：{0}', [dir]));
      final m = (await _exec(c, 'uname -m', (_) {})).trim(), arch = const {'x86_64': 'x64', 'amd64': 'x64', 'aarch64': 'aarch64', 'arm64': 'aarch64'}[m];
      if (arch == null) throw GwError(GwError.badMessage, tr('不支持的处理器 {0}', [m]));
      final opts = '-k $dir/$key -a $host -p $port';
      await _send(c, '$dir/$key', keyFile);
      final String install;
      if (package == null && releaseAddress.isEmpty) {
        log(tr('服务器正在从 GitHub 下载并安装…'));
        const u = '$releaseUrl/latest/download/get.sh';
        // 译文里的单引号会破坏脚本
        final fail = tr('下载失败，GitHub 上可能还没有发布包').replaceAll("'", '’');
        install = "if command -v curl >/dev/null; then curl -fsSL -o get.sh '$u'; else wget -qO get.sh '$u'; fi || { echo '$fail: $u'; false; } && sh get.sh $opts";
      } else {
        final String sha;
        if (package == null) {
          final i = await ReleaseInfo.latest(arch);
          sha = i.sha256;
          log(tr('官方版本 {0}，签名有效。服务器正在下载…', [i.version]));
          await _exec(c, "cd $dir && if command -v curl >/dev/null; then curl -fsSL -o p.tgz '${i.url}'; else wget -qO p.tgz '${i.url}'; fi", log);
        } else {
          final n = package.uri.pathSegments.last;
          if (n.contains(arch == 'x64' ? 'aarch64' : 'x64')) throw GwError(GwError.badMessage, tr('服务器是 {0}，安装包不匹配：{1}', [arch, n]));
          final total = await package.length();
          log(tr('上传安装包（{0} MB）…', [(total / 1048576).toStringAsFixed(1)]));
          sha = await _upload(c, package, '$dir/p.tgz', (n) => progress?.call(n, total));
        }
        log(tr('核对并安装…'));
        install = "echo '$sha  p.tgz' | sha256sum -c --quiet && tar xzf p.tgz && cd qcc_gateway* && sh install.sh $opts";
      }
      ServerLink? r;
      await _exec(c, "cd $dir && { $install; }; r=\$?; rm -rf $dir; exit \$r", (l) {
        if (l.startsWith('QCC_RESULT ')) {
          r = ServerLink.parse(l.substring(11));
        } else {
          log(l);
        }
      });
      if (r == null) throw GwError(GwError.io, tr('安装脚本没有返回服务器身份'));
      return ServerLink(host, r!.port, r!.admin, r!.node);
    } on SSHError catch (e) {
      if (refused) throw GwError(0, tr('已取消：没有信任这台服务器的指纹'));
      if (e is SSHAuthFailError) throw GwError(GwError.notAuthorised, tr('SSH 登录失败：密码不正确，或服务器不允许 root 用密码登录'));
      throw GwError(0, tr('SSH 错误：{0}', [e is SSHMessageError ? (e as SSHMessageError).message : e]));
    } finally {
      c.close();
    }
  }

  /// 执行命令；逐行回调；返回标准输出。非 0 退出抛错。
  static Future<String> _exec(SSHClient c, String cmd, void Function(String) line) async {
    final s = await c.execute(cmd), out = StringBuffer();
    String last = '';
    Future<void> pump(Stream<Uint8List> x, bool keep) => x.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).forEach((l) {
      if (keep) out.writeln(l);
      if (l.trim().isNotEmpty) {
        last = l;
        line(l);
      }
    });
    await Future.wait([pump(s.stdout, true), pump(s.stderr, false)]);
    await s.done;
    if (s.exitCode != 0) throw GwError(GwError.io, last.isEmpty ? tr('命令执行失败（{0}）', [s.exitCode]) : last);
    return out.toString();
  }

  static Future<void> _send(SSHClient c, String to, String text) async {
    final s = await c.execute('cat > $to');
    s.stdin.add(Uint8List.fromList(utf8.encode(text)));
    await s.stdin.close();
    await s.done;
    if (s.exitCode != 0) throw GwError(GwError.io, tr('写入 {0} 失败', [to]));
  }

  static Future<String> _upload(SSHClient c, File f, String to, void Function(int) on) async {
    final s = await c.execute('cat > $to'), d = SHA256Digest();
    var n = 0;
    await s.stdin.addStream(
      f.openRead().map((b) {
        final x = b is Uint8List ? b : Uint8List.fromList(b);
        d.update(x, 0, x.length);
        on(n += x.length);
        return x;
      }),
    );
    await s.stdin.close();
    await s.done;
    if (s.exitCode != 0) throw GwError(GwError.io, tr('上传失败（磁盘空间不足？）'));
    final h = Uint8List(32);
    d.doFinal(h, 0);
    return hexOf(h);
  }
}

Future<String> fileSha256(File f) async {
  final d = SHA256Digest(), h = Uint8List(32);
  await for (final b in f.openRead()) {
    d.update(b is Uint8List ? b : Uint8List.fromList(b), 0, b.length);
  }
  d.doFinal(h, 0);
  return hexOf(h);
}

/// 以 root 执行一条命令，返回（退出码，输出）。
Future<(int, String)> runRoot(GwConn conn, String cmd, {Duration timeout = const Duration(seconds: 60)}) async {
  final s = await conn.open({'kind': 'shell', 'user': 'root', 'cols': 200, 'rows': 50}, interactive: true);
  final b = StringBuffer(), end = RegExp(r'QCC_BEGIN\r?\n([\s\S]*?)QCC_END_(\d+)');
  try {
    await s.write(Uint8List.fromList(utf8.encode(" stty -echo; printf 'QCC_%s\\n' BEGIN; { $cmd; } 2>&1; printf 'QCC_%s_%s\\n' END \$?; exit\n")));
    while (!end.hasMatch(b.toString())) {
      final d = await s.read().timeout(timeout, onTimeout: () => throw GwError(0, tr('服务器没有响应')));
      if (d == null) break;
      b.write(utf8.decode(d, allowMalformed: true));
    }
  } finally {
    s.eof();
  }
  final m = end.firstMatch(b.toString());
  if (m == null) throw GwError(GwError.io, tr('命令没有返回结果'));
  return (int.parse(m.group(2)!), m.group(1)!.replaceAll('\r', '').trim());
}

/// 把公钥放到服务器（用现有的登录）。[name] 只用于文件名。
Future<void> authorizeKey(GwConn conn, String keyFile, String name, String address) async {
  final r = Random.secure(), id = [for (var i = 0; i < 12; i++) r.nextInt(16).toRadixString(16)].join();
  final n = name.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '').replaceFirst(RegExp(r'^-+'), ''), dir = '/root/.qccterm-$id';
  final to = '$dir/${n.isEmpty ? 'qcc_term' : n}-${address.substring(address.length - 6)}.dsapublic';
  final tmp = await Directory.systemTemp.createTemp('qccterm'), f = RemoteFiles(conn, 'root');
  try {
    final local = File('${tmp.path}/key.dsapublic');
    await local.writeAsString(keyFile, flush: true);
    await f.mkdir(dir);
    await f.upload(local, to);
    final (rc, out) = await runRoot(conn, 'qccgw add $to; r=\$?; rm -rf $dir; (exit \$r)');
    if (rc != 0) throw GwError(GwError.io, out);
  } finally {
    await tmp.delete(recursive: true);
  }
}

/// 随机密码（约 140 位强度），去掉容易看错的字符。
String newPassword() {
  const abc = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789';
  final r = Random.secure();
  return [for (var i = 0; i < 24; i++) abc[r.nextInt(abc.length)]].join();
}

/// 通过 QCC-SSL 终端更换 Linux 用户的密码。密码经关闭回显的标准输入送入，不出现在命令行与历史记录里。
Future<void> changePassword(GwConn conn, String user, String password, {String via = 'chpasswd'}) async {
  if (!RegExp(r'^[a-z_][a-z0-9_-]{0,31}$').hasMatch(user) || password.contains(RegExp(r'[\r\n]'))) throw ArgumentError(tr('参数无效'));
  final s = await conn.open({'kind': 'shell', 'user': user == 'root' ? null : 'root', 'cols': 200, 'rows': 24}, interactive: true);
  Future<String> until(RegExp want) async {
    final b = StringBuffer();
    while (!want.hasMatch(b.toString())) {
      final d = await s.read().timeout(const Duration(seconds: 20), onTimeout: () => throw GwError(0, tr('服务器没有响应')));
      if (d == null) break;
      b.write(utf8.decode(d, allowMalformed: true));
    }
    return want.firstMatch(b.toString())?.group(0) ?? '';
  }

  try {
    // 引号拆开标记，避免把命令本身的回显当成结果
    await s.write(
      Uint8List.fromList(
        utf8.encode(" stty -echo; printf 'QCC_%s\\n' READY; IFS= read -r P; printf '$user:%s\\n' \"\$P\" | $via && printf 'QCC_%s\\n' DONE || printf 'QCC_%s\\n' FAIL; unset P; stty echo; exit\n"),
      ),
    );
    if (await until(RegExp('QCC_READY')) == '') throw GwError(GwError.io, tr('终端没有就绪'));
    await s.write(Uint8List.fromList(utf8.encode('$password\n')));
    if (await until(RegExp('QCC_(DONE|FAIL)')) != 'QCC_DONE') throw GwError(GwError.io, tr('更换密码失败，原密码仍然有效'));
  } finally {
    s.eof();
  }
}
