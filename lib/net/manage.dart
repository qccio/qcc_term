import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import '../i18n/text.dart';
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
        final r = await s.ctrl().timeout(const Duration(minutes: 3), onTimeout: () => throw GwError(0, tr('服务器没有响应')));
        s.eof();
        if (r == null || r['ok'] != true) throw GwError(GwError.io, tr('没有得到服务器确认'));
        return serverText('${r['msg']}');
      });

  static Uint8List text(String adminId, String addr, String op, String args, String nonce) =>
      Uint8List.fromList(utf8.encode('QCCGW-MANAGE/1\n$adminId\n$addr\n$op\n${hexOf(SHA256Digest().process(Uint8List.fromList(utf8.encode(args))))}\n$nonce\n'));

  static Future<T> _friendly<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on GwError catch (e) {
      if (e.raw.contains('管理端不支持') || e.raw.contains('这个版本的网关不支持')) throw GwError(GwError.tooOld, tr('服务器上的网关版本较旧，请先升级'));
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
  if (o['boot'] != true) r.add(Finding(Level.bad, tr('网关没有设为开机自启'), tr('服务器重启后将无法连接。在终端执行：systemctl enable qcc-gateway')));
  if (o['auditOk'] != true) r.add(Finding(Level.bad, tr('安全日志不完整'), tr('日志可能被人改动过。请检查最近的登录记录，确认服务器是否安全')));
  if (mail['error'] != null) {
    r.add(Finding(Level.bad, tr('邮件通报配置有错误'), serverText('${mail['error']}'), 'mail'));
  } else if (mail['on'] != true) {
    r.add(Finding(Level.warn, tr('还没有设置邮件通报'), tr('设置后，每次有人登录都会立即收到邮件'), 'mail'));
  } else if (st?['ok'] == false) {
    r.add(Finding(Level.bad, tr('邮件发送失败'), serverText('${st!['msg']}'), 'mail'));
  } else {
    r.add(Finding(Level.ok, tr('邮件通报已启用'), tr('发送到 {0}', [mail['to']])));
  }
  if (ssh['restoring'] == true) {
    r.add(Finding(Level.warn, tr('SSH 已停止，等待确认'), tr('10 分钟内没有确认会自动恢复')));
  } else if (ssh['open'] == true) {
    r.add(Finding(Level.warn, tr('SSH 仍然打开'), tr('确认 Qcc_term 能正常登录后，可以关闭它，减少被攻击的机会'), 'ssh'));
  } else if (ssh['boot'] == true) {
    r.add(Finding(Level.warn, tr('SSH 已停止，但重启后会打开'), '', 'ssh'));
  } else {
    r.add(Finding(Level.ok, tr('SSH 已关闭')));
  }
  if (o['relay'] == 'open') r.add(Finding(Level.warn, tr('中转对所有人开放'), tr('任何人都可以经这台服务器连接其他 QCC-SSL 服务器，会消耗流量')));
  if (o['busy'] == true) r.add(Finding(Level.bad, tr('负载过高，访客暂时收到 503'), tr('恢复后自动放开。名单里的证书和 Qcc_term 登录不受影响')));
  final ports = [for (final p in o['ports'] as List? ?? const []) p as Map];
  if (ports.any((p) => p['level'] != null)) {
    // 网关 0.8.0 起会识别端口在跑什么
    List<String> of(String level) => {for (final p in ports) if (p['level'] == level) '${p['proto']} ${p['port']}（${portKind(p)}）'}.toList();
    final bad = of('bad'), warn = of('warn');
    if (bad.isNotEmpty) r.add(Finding(Level.bad, tr('{0} 个端口有风险', [bad.length]), tr('{0}。建议在下面的端口列表里禁止外部访问', [bad.join(listSep)])));
    if (warn.isNotEmpty) r.add(Finding(Level.warn, tr('{0} 个端口需要确认', [warn.length]), tr('{0}。认识的标记为已确认，不需要的停止或禁止外部访问', [warn.join(listSep)])));
    if (bad.isEmpty && warn.isEmpty) r.add(Finding(Level.ok, tr('对外的端口都已识别或确认')));
  }
  final open = {for (final p in o['ports'] as List? ?? const []) if (p['scope'] == 'public' && !isGateway(p as Map)) '${p['proto']} ${p['port']}'};
  if (!ports.any((p) => p['level'] != null)) r.add(open.isEmpty ? Finding(Level.ok, tr('只有网关的端口对外开放')) : Finding(Level.warn, tr('另有 {0} 个端口可能从外网访问', [open.length]), tr('{0}。不认识或不需要的应该关闭', [open.join(listSep)])));
  final disk = n('diskTotalMb') > 0 ? n('diskFreeMb') / n('diskTotalMb') : 1.0, mem = n('memTotalMb') > 0 ? n('memFreeMb') / n('memTotalMb') : 1.0;
  if (disk < .1 && n('diskFreeMb') < 20480) r.add(Finding(disk < .03 ? Level.bad : Level.warn, tr('磁盘空间不足'), tr('只剩 {0}。写满后很多程序会停止工作', [sizeMb(n('diskFreeMb'))])));
  if (mem < .1) r.add(Finding(Level.warn, tr('内存不足'), tr('可用内存只剩 {0}', [sizeMb(n('memFreeMb'))])));
  if (n('cpu') > 90) r.add(Finding(Level.warn, tr('CPU 很忙'), tr('当前使用率 {0}%', [n('cpu')])));
  return r..sort((a, b) => b.level.index - a.level.index);
}

/// 网关自己监听的端口（主端口和端口映射）。新版网关按进程判断；旧版只能看程序名
bool isGateway(Map p) => p['mine'] is bool ? p['mine'] == true : '${p['program']}'.startsWith('qcc.gateway.');

/// 占用端口的服务和程序
String portProgram(Map p) {
  final s = [if ('${p['unit']}'.isNotEmpty) p['unit'], if ('${p['program']}'.isNotEmpty) p['program']].join('  ');
  return s.isEmpty ? tr('未知程序') : s;
}

/// 端口类型的名称
String portKind(Map p) => switch ('${p['kind']}') {
      'qssl' => p['verified'] == true ? tr('QCC-SSL 已核对') : 'QCC-SSL',
      'tls' => '${p['detail']}'.isEmpty ? 'TLS' : '${p['detail']}'.replaceFirst('TLSv', 'TLS '),
      'http' => tr('明文 HTTP'),
      'ssh' => 'SSH',
      'database' => tr('数据库'),
      'mail' => tr('邮件'),
      'ftp' => tr('明文 FTP'),
      'vnc' => tr('远程桌面'),
      'udp' => 'UDP',
      '' => tr('正在识别…'),
      _ => tr('未识别'),
    };

String sizeMb(num mb) => mb >= 1024 ? '${(mb / 1024).toStringAsFixed(1)} GB' : '${mb.round()} MB';

/// 事件名称 → 说明；第二项 = 是否需要留意。
(String, bool) eventText(Map<String, dynamic> e) => switch ('${e['event']}') {
      'login.ok' => e['fresh'] == 'country' ? (tr('登录成功（第一次从这个国家登录）'), true) : (tr('登录成功'), false),
      'login.resume' => (tr('断线后恢复'), false),
      'login.fail' => (tr('登录失败：{0}', [serverText('${e['reason'] ?? ''}')]), true),
      'login.blocked' => (e['reason'] == null ? tr('多次失败，来源已封锁') : tr('来源已封锁 {0} 小时：{1}', [((e['minutes'] as num? ?? 60) / 60).round(), serverText('${e['reason']}')]), true),
      'login.unblocked' => (tr('已在服务器上解除封锁：{0}', [e['ip']]), false),
      'keys.changed' => (tr('登录证书有变化：{0}', [[if ('${e['added'] ?? ''}'.isNotEmpty) tr('新增 {0}', [e['added']]), if ('${e['removed'] ?? ''}'.isNotEmpty) tr('删除 {0}', [e['removed']]), if ('${e['changed'] ?? ''}'.isNotEmpty) tr('修改 {0}', [e['changed']])].join(listSep)]), true),
      'config' => (tr('修改设置：{0}', [serverText('${e['detail'] ?? ''}')]), true),
      'config.denied' => (tr('修改设置被拒绝：签名无效'), true),
      'config.warn' => (serverText('${e['detail'] ?? ''}'), true),
      'revoked' => (tr('授权已撤销，连接已断开'), true),
      'start' => (tr('网关启动{0}', [e['version'] == null ? '' : ' ${e['version']}']), false),
      'stop' => (tr('网关停止'), false),
      'net.exit' => (tr('网络进程异常退出，已自动重启'), true),
      'audit.broken' => (tr('安全日志不完整'), true),
      'load.high' => (tr('负载偏高：{0} {1}%，持续 {2} 分钟{3}', [_res(e), e['value'], e['minutes'], _top(e)]), true),
      'load.busy' => (tr('负载过高：{0} {1}%，持续 {2} 分钟{3}', [_res(e), e['value'], e['minutes'], _top(e)]), true),
      'load.ok' => (tr('负载恢复正常：{0} {1}%', [_res(e), e['value']]), false),
      'disk.low' => (tr('磁盘空间不足：只剩 {0}', [sizeMb(e['freeMb'] as num? ?? 0)]), true),
      'traffic.high' => (tr('流量异常：{0} Mbps，平均 {1} Mbps', [e['mbps'], e['average']]), true),
      'port.new' => (tr('出现新的监听端口 {0}：{1}', ['${e['proto']} ${e['port']}（${portKind(e)}）', portProgram(e)]), true),
      'port.changed' => (tr('端口 {0} 换了程序：{1}', ['${e['proto']} ${e['port']}', portProgram(e)]), true),
      'proc.temp' => (tr('有程序从临时目录运行：{0}', [e['exe']]), true),
      final x => (x, false),
    };

String _res(Map e) => e['what'] == 'mem' ? tr('内存') : 'CPU';
String _top(Map e) => '${e['top'] ?? ''}'.isEmpty ? '' : '（${e['top']}）';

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
