import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../i18n/text.dart';
import 'conn.dart';
import 'qssl.dart';
import 'sha3.dart';

/// 规范地址：IPv4、IPv6（可带方括号）或域名。无效返回 null。
String? normalizeHost(String s) {
  s = s.trim();
  if (s.startsWith('[') && s.endsWith(']')) s = s.substring(1, s.length - 1);
  if (s.contains(':') || RegExp(r'^[0-9.]+$').hasMatch(s)) {
    final a = InternetAddress.tryParse(s);
    return a == null || a.isLinkLocal ? null : a.address.toLowerCase();
  }
  return s.length <= 253 && RegExp(r'^[0-9A-Za-z]([0-9A-Za-z-]*[0-9A-Za-z])?(\.[0-9A-Za-z]([0-9A-Za-z-]*[0-9A-Za-z])?)*$').hasMatch(s) ? s.toLowerCase() : null;
}

/// 服务器连接串（qccgw info 的输出）：qccgw://host:port/?admin=…&node=…  不含秘密。
class ServerLink {
  final String host, admin, node;
  final int port;
  ServerLink(this.host, this.port, this.admin, this.node);

  static final _addr = RegExp(r'^Q[1-9A-HJ-NP-Za-km-z]{33}$');

  static ServerLink parse(String text) {
    // 从终端复制时可能带换行、空格或引号
    final s = text.replaceAll(RegExp('[\\s\'"‘’“”]'), '');
    final u = Uri.tryParse(s);
    if (!s.startsWith('qccgw://')) throw FormatException(tr('应以 qccgw:// 开头，请复制整行'));
    if (u == null || u.host.isEmpty || !u.hasPort || u.port < 1) throw FormatException(tr('地址或端口格式不对。IPv6 要整个放在方括号里：qccgw://[2001:db8::1]:9443/…'));
    final a = u.queryParameters['admin'] ?? '', n = u.queryParameters['node'] ?? '';
    if (!_addr.hasMatch(a) || !_addr.hasMatch(n)) throw FormatException(tr('连接串不完整，请复制整行'));
    return ServerLink(u.host, u.port, a, n);
  }
}

class RemoteFile {
  final String name, type, owner, group;
  final int size, mode;
  final DateTime modified;
  final String? linkTo;
  final bool linkToDir;
  RemoteFile(Map<String, dynamic> m)
      : name = '${m['n']}',
        type = '${m['t']}',
        size = (m['s'] as num).toInt(),
        modified = DateTime.fromMillisecondsSinceEpoch((m['m'] as num).toInt()),
        mode = (m['p'] as num).toInt(),
        owner = '${m['u']}',
        group = '${m['g']}',
        linkTo = m['to'] as String?,
        linkToDir = m['toDir'] == true;

  /// 存到本机时使用的文件名（Windows 不允许的字符换成 _）
  String get localName => Platform.isWindows ? name.replaceAll(RegExp(r'[<>:"\\|?*\x01-\x1f]'), '_') : name;

  bool get isDir => type == 'd';
  bool get opensAsDir => isDir || linkToDir;
  String get modeText {
    const r = 'rwxrwxrwx';
    return (isDir ? 'd' : type == 'l' ? 'l' : '-') + [for (var i = 0; i < 9; i++) (mode >> (8 - i)) & 1 == 1 ? r[i] : '-'].join();
  }
}

typedef OnBytes = void Function(int delta);

/// 文件操作。每个操作一条流；user = Linux 用户。
class RemoteFiles {
  final GwConn conn;
  final String user;
  RemoteFiles(this.conn, this.user);

  Future<GwStream> _op(String op, String path, [Map<String, Object?> more = const {}]) =>
      conn.open({'kind': 'file', 'user': user, 'op': op, 'path': path, ...more});

  Future<Map<String, dynamic>> _simple(String op, String path, [Map<String, Object?> more = const {}]) async {
    final s = await _op(op, path, more);
    s.eof();
    await s.read();
    return s.openedInfo;
  }

  /// 返回（真实路径，条目）。
  Future<(String, List<RemoteFile>)> list(String dir) async {
    final s = await _op('list', dir);
    s.eof();
    final b = BytesBuilder(copy: false);
    for (Uint8List? d; (d = await s.read()) != null;) {
      b.add(d!);
    }
    final files = [for (final l in const LineSplitter().convert(utf8.decode(b.takeBytes()))) if (l.isNotEmpty) RemoteFile(jsonDecode(l) as Map<String, dynamic>)];
    // 服务器可能已被攻陷：带路径的文件名会让下载写到所选目录之外
    if (files.any((f) => f.name.isEmpty || f.name == '.' || f.name == '..' || f.name.contains(RegExp(r'[/\x00]')))) {
      throw GwError(GwError.badMessage, tr('服务器返回了危险的文件名，已停止'));
    }
    files.sort((x, y) => x.opensAsDir != y.opensAsDir ? (x.opensAsDir ? -1 : 1) : x.name.toLowerCase().compareTo(y.name.toLowerCase()));
    return ('${s.openedInfo['path'] ?? dir}', files);
  }

  Future<void> mkdir(String path) => _simple('mkdir', path);
  Future<void> rename(String path, String to) => _simple('rename', path, {'to': to});
  Future<void> delete(String path, {bool recursive = false}) => _simple('delete', path, {'recursive': recursive});

  /// 下载到本机：先写临时文件，SHA3-256 一致后才改名。
  Future<void> download(String path, File to, {OnBytes? on, bool Function()? cancelled}) async {
    final s = await _op('get', path);
    s.eof();
    final tmp = File('${to.path}.qccpart'), out = await tmp.open(mode: FileMode.write);
    final h = Sha3();
    try {
      try {
        for (Uint8List? d; (d = await s.read()) != null;) {
          if (cancelled?.call() ?? false) {
            s.reset();
            throw GwError(GwError.io, tr('已取消'));
          }
          h.add(d!);
          await out.writeFrom(d);
          on?.call(d.length);
        }
      } finally {
        await out.close();
      }
      final c = await s.ctrl();
      if (c == null || c['sha3'] != hexOf(h.finish())) throw GwError(GwError.io, tr('下载内容校验失败'));
      await tmp.rename(to.path);
    } catch (_) {
      if (await tmp.exists()) await tmp.delete();
      rethrow;
    }
  }

  /// 上传。网关先写临时文件，SHA3-256 一致才替换目标；中途断开不影响原文件。
  Future<void> upload(File from, String path, {bool overwrite = false, OnBytes? on, bool Function()? cancelled}) async {
    final s = await _op('put', path, {'overwrite': overwrite});
    final h = Sha3(), f = await from.open();
    try {
      while (true) {
        final d = await f.read(65536);
        if (d.isEmpty) break;
        if (cancelled?.call() ?? false) throw GwError(GwError.io, tr('已取消'));
        h.add(d);
        await s.write(d);
        on?.call(d.length);
      }
      s.sendCtrl({'sha3': hexOf(h.finish())});
      s.eof();
      final r = await s.ctrl();
      if (r == null || r['ok'] != true) throw GwError(GwError.io, tr('上传没有得到确认'));
    } catch (_) {
      s.reset();
      rethrow;
    } finally {
      await f.close();
    }
  }
}
