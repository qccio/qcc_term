import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import 'conn.dart';
import 'qssl.dart';

/// 网关设置接口（网关 0.4.0 起）。读取直接返回；修改需要证书私钥对这次操作再签名一次。
class GatewayManage {
  final GwConn conn;
  final String adminId;
  GatewayManage(this.conn, this.adminId);

  Future<Map<String, dynamic>> read(String op) => _friendly(() async {
        final s = await conn.open({'kind': 'manage', 'op': op});
        s.eof();
        final b = BytesBuilder(copy: false);
        for (Uint8List? d; (d = await s.read()) != null;) {
          b.add(d!);
        }
        return jsonDecode(utf8.decode(b.takeBytes())) as Map<String, dynamic>;
      });

  /// 返回网关给出的结果说明。
  Future<String> change(String op, Map<String, Object?> args, GwIdentity me) => _friendly(() async {
        final a = jsonEncode(args), s = await conn.open({'kind': 'manage', 'op': op, 'args': a});
        final sig = await me.sign(text(adminId, me.address, op, a, '${s.openedInfo['nonce']}'));
        s.sendCtrl({'pk': b64u(me.publicKey), 'sig': b64u(sig)});
        final r = await s.ctrl().timeout(const Duration(minutes: 3), onTimeout: () => throw GwError(0, '服务器没有响应'));
        s.eof();
        if (r == null || r['ok'] != true) throw GwError(GwError.io, '没有得到服务器确认');
        return '${r['msg']}';
      });

  static Uint8List text(String adminId, String addr, String op, String args, String nonce) =>
      Uint8List.fromList(utf8.encode('QCCGW-MANAGE/1\n$adminId\n$addr\n$op\n${hexOf(SHA256Digest().process(Uint8List.fromList(utf8.encode(args))))}\n$nonce\n'));

  static Future<T> _friendly<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on GwError catch (e) {
      if (e.message.contains('管理端不支持') || e.message.contains('这个版本的网关不支持')) throw GwError(e.code, '服务器上的网关版本较旧，请先升级');
      rethrow;
    }
  }
}

enum Level { ok, warn, bad }

/// 概览里的一条结论。[fix] = 界面提供的处理方式。
class Finding {
  final Level level;
  final String title, detail, fix;
  const Finding(this.level, this.title, [this.detail = '', this.fix = '']);
}

/// 把服务器状态变成普通人能看懂的结论，问题在前。
List<Finding> findings(Map<String, dynamic> o) {
  final r = <Finding>[];
  final ssh = o['ssh'] as Map? ?? const {}, mail = o['mail'] as Map? ?? const {}, st = mail['state'] as Map?;
  num n(String k) => o[k] as num? ?? 0;
  if (o['boot'] != true) r.add(const Finding(Level.bad, '网关没有设为开机自启', '服务器重启后将无法连接。在终端执行：systemctl enable qcc-gateway'));
  if (o['auditOk'] != true) r.add(const Finding(Level.bad, '安全日志不完整', '日志可能被人改动过。请检查最近的登录记录，确认服务器是否安全'));
  if (mail['error'] != null) {
    r.add(Finding(Level.bad, '邮件通报配置有错误', '${mail['error']}', 'mail'));
  } else if (mail['on'] != true) {
    r.add(const Finding(Level.warn, '还没有设置邮件通报', '设置后，每次有人登录都会立即收到邮件', 'mail'));
  } else if (st?['ok'] == false) {
    r.add(Finding(Level.bad, '邮件发送失败', '${st!['msg']}', 'mail'));
  } else {
    r.add(Finding(Level.ok, '邮件通报已启用', '发送到 ${mail['to']}'));
  }
  if (ssh['restoring'] == true) {
    r.add(const Finding(Level.warn, 'SSH 已停止，等待确认', '10 分钟内没有确认会自动恢复'));
  } else if (ssh['open'] == true) {
    r.add(const Finding(Level.warn, 'SSH 仍然打开', '确认 Qcc_term 能正常登录后，可以关闭它，减少被攻击的机会', 'ssh'));
  } else if (ssh['boot'] == true) {
    r.add(const Finding(Level.warn, 'SSH 已停止，但重启后会打开', '', 'ssh'));
  } else {
    r.add(const Finding(Level.ok, 'SSH 已关闭'));
  }
  final open = {for (final p in o['ports'] as List? ?? const []) if (p['scope'] == 'public' && !isGateway(p as Map)) '${p['proto']} ${p['port']}'};
  r.add(open.isEmpty ? const Finding(Level.ok, '只有网关的端口对外开放') : Finding(Level.warn, '另有 ${open.length} 个端口可能从外网访问', '${open.join('、')}。不认识或不需要的应该关闭'));
  final disk = n('diskTotalMb') > 0 ? n('diskFreeMb') / n('diskTotalMb') : 1.0, mem = n('memTotalMb') > 0 ? n('memFreeMb') / n('memTotalMb') : 1.0;
  if (disk < .1 && n('diskFreeMb') < 20480) r.add(Finding(disk < .03 ? Level.bad : Level.warn, '磁盘空间不足', '只剩 ${sizeMb(n('diskFreeMb'))}。写满后很多程序会停止工作'));
  if (mem < .1) r.add(Finding(Level.warn, '内存不足', '可用内存只剩 ${sizeMb(n('memFreeMb'))}'));
  if (n('cpu') > 90) r.add(Finding(Level.warn, 'CPU 很忙', '当前使用率 ${n('cpu')}%'));
  return r..sort((a, b) => b.level.index - a.level.index);
}

/// 网关自己监听的端口（主端口和端口映射）
bool isGateway(Map p) => '${p['program']}'.startsWith('qcc.gateway.');

String sizeMb(num mb) => mb >= 1024 ? '${(mb / 1024).toStringAsFixed(1)} GB' : '${mb.round()} MB';

/// 事件名称 → 说明；第二项 = 是否需要留意。
(String, bool) eventText(Map<String, dynamic> e) => switch ('${e['event']}') {
      'login.ok' => ('登录成功', false),
      'login.resume' => ('断线后恢复', false),
      'login.fail' => ('登录失败：${e['reason'] ?? ''}', true),
      'login.blocked' => ('多次失败，来源已封锁', true),
      'keys.changed' => ('登录证书有变化：${[if ('${e['added'] ?? ''}'.isNotEmpty) '新增 ${e['added']}', if ('${e['removed'] ?? ''}'.isNotEmpty) '删除 ${e['removed']}', if ('${e['changed'] ?? ''}'.isNotEmpty) '修改 ${e['changed']}'].join('，')}', true),
      'config' => ('修改设置：${e['detail'] ?? ''}', true),
      'config.denied' => ('修改设置被拒绝：签名无效', true),
      'config.warn' => ('${e['detail'] ?? ''}', true),
      'revoked' => ('授权已撤销，连接已断开', true),
      'start' => ('网关启动${e['version'] == null ? '' : ' ${e['version']}'}', false),
      'stop' => ('网关停止', false),
      'net.exit' => ('网络进程异常退出，已自动重启', true),
      'audit.broken' => ('安全日志不完整', true),
      final x => (x, false),
    };

/// 一次登录有终端和文件两条连接：5 秒内内容相同的合并成一条。第二项 = 条数。
List<(Map<String, dynamic>, int)> mergeEvents(List<Map<String, dynamic>> l) {
  final r = <(Map<String, dynamic>, int)>[];
  String key(Map<String, dynamic> e) => [for (final k in const ['event', 'addr', 'ip', 'device', 'detail', 'reason']) e[k]].join('|');
  for (final e in l) {
    final p = r.isEmpty ? null : r.last;
    if (p != null && key(p.$1) == key(e) && ((p.$1['at'] as num) - (e['at'] as num)).abs() <= 5000) {
      r.last = (p.$1, p.$2 + 1);
    } else {
      r.add((e, 1));
    }
  }
  return r;
}
