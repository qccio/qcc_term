import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../i18n/text.dart';
import '../net/conn.dart';

/// 一台 VPS 的连接资料。都是公开信息，不含任何密钥。
class Vps {
  String name, group, host;
  int port;

  /// 登录用的证书地址；空 = 还没有选择
  String cert;

  /// 中转：空 = 直接连接；列表里另一台服务器的 admin；或 qccrelay:// 链接
  String relay;

  /// 网关的管理身份与业务身份。adminId 是信任的根：连接时必须由对方签名证明。
  final String admin, node;
  Vps({required this.name, required this.group, required this.host, required this.port, required this.admin, required this.node, this.cert = '', this.relay = ''});

  Vps.fromJson(Map<String, dynamic> j)
      : name = '${j['name']}',
        group = '${j['group'] ?? ''}',
        host = '${j['host']}',
        port = (j['port'] as num).toInt(),
        admin = '${j['admin']}',
        node = '${j['node']}',
        cert = '${j['cert'] ?? ''}',
        relay = '${j['relay'] ?? ''}';

  /// 界面上显示的名称。以 IP 作名称的（旧版本没有填名称时）只显示一部分
  String get title => name.isNotEmpty && name != host ? name : maskHost(host);

  Map<String, Object?> toJson() => {'name': name, 'group': group, 'host': host, 'port': port, 'admin': admin, 'node': node, 'cert': cert, if (relay.isNotEmpty) 'relay': relay};
}

String maskHost(String h) {
  if (h.contains(':')) return '${h.split(':').take(2).join(':')}:…';
  final p = h.split('.');
  return p.length == 4 && p.every((x) => int.tryParse(x) != null) ? '${p[0]}.${p[1]}.*.*' : h;
}

/// 本机设置与 VPS 列表（应用支持目录 qcc_term.json）。
class AppStore extends ChangeNotifier {
  static const maxServers = 64;
  static const ttlChoices = [30, 60, 120, 240, 360];
  final List<Vps> servers = [];

  /// 分组的显示顺序，包括还没有服务器的分组；'' = 默认分组。组内的顺序就是 [servers] 里的顺序
  final List<String> groupNames = [];

  /// 收起的分组
  final Set<String> folded = {};

  /// 会话时长（分钟）；服务器可以设得更短。
  int ttlMinutes = 120;

  /// 界面语言；空 = 跟随系统
  String language = '';
  File? _file;

  Future<void> load() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final f = _file = File('${dir.path}/qcc_term.json');
    if (!await f.exists()) return;
    try {
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      servers.addAll([for (final x in j['servers'] as List) Vps.fromJson(x as Map<String, dynamic>)]);
      language = '${j['language'] ?? ''}';
      groupNames.addAll([for (final x in j['groups'] as List? ?? const []) '$x']);
      folded.addAll([for (final x in j['folded'] as List? ?? const []) '$x']);
      _syncGroups();
      final t = (j['ttl'] as num?)?.toInt();
      if (ttlChoices.contains(t)) ttlMinutes = t!;
    } catch (e) {
      // 文件损坏：留下副本，不覆盖
      await f.rename('${f.path}.bad-${DateTime.now().millisecondsSinceEpoch}');
      debugPrint('qcc_term.json 无法读取：$e');
    }
    notifyListeners();
  }

  Future<void> _writing = Future.value();

  /// 依次写入：连续拖动时不会有两次写入互相覆盖
  Future<void> save() {
    _syncGroups();
    notifyListeners();
    return _writing = _writing.then((_) => _write(), onError: (Object _) => _write());
  }

  Future<void> _write() async {
    final f = _file;
    if (f == null) return;
    final t = File('${f.path}.tmp');
    await t.writeAsString(const JsonEncoder.withIndent(' ').convert({'version': 1, 'ttl': ttlMinutes, if (language.isNotEmpty) 'language': language, 'groups': groupNames, if (folded.isNotEmpty) 'folded': [...folded], 'servers': servers}), flush: true);
    await t.rename(f.path);
  }

  /// 这台服务器的中转；直接连接返回 null。设置的中转已经不在列表里时抛 [FormatException]。
  Relay? relayOf(Vps v) {
    if (v.relay.isEmpty) return null;
    final s = servers.where((x) => x.admin == v.relay).firstOrNull;
    final r = s != null ? Relay(s.host, s.port, s.node) : Relay.parse(v.relay);
    return r ?? (throw FormatException(tr('设置的中转服务器已经不在列表里，请在“编辑”里重新选择')));
  }

  /// 没有填写名称时的默认名
  String newName() {
    for (var i = 1;; i++) {
      if (!servers.any((v) => v.name == tr('服务器 {0}', [i]))) return tr('服务器 {0}', [i]);
    }
  }

  // ---- 分组 ----

  static String groupTitle(String g) => g.isEmpty ? tr('默认') : g;

  /// 用户输入的分组名 → 保存用的名称
  static String groupKey(String s) => s.trim() == tr('默认') ? '' : s.trim();

  /// 服务器用到、但还没有登记的分组排到最后；去掉重复
  void _syncGroups() {
    for (final v in servers) {
      v.group = groupKey(v.group);
    }
    final all = {...groupNames, for (final v in servers) v.group};
    groupNames
      ..clear()
      ..addAll(all);
    folded.retainWhere(all.contains);
  }

  /// 按显示顺序列出各组。默认分组里没有服务器时不显示。
  Map<String, List<Vps>> get groups {
    final m = {for (final g in groupNames) g: <Vps>[]};
    for (final v in servers) {
      (m[v.group] ??= []).add(v);
    }
    if (m['']?.isEmpty ?? false) m.remove('');
    return m;
  }

  /// 新建分组；重名返回 false
  bool addGroup(String name) {
    final g = groupKey(name);
    if (g.isEmpty || groupNames.contains(g)) return false;
    groupNames.add(g);
    return true;
  }

  /// 重命名分组；与别的分组重名返回 false
  bool renameGroup(String from, String name) {
    final to = groupKey(name);
    if (to == from) return true;
    final i = groupNames.indexOf(from);
    if (to.isEmpty || i < 0 || groupNames.contains(to)) return false;
    groupNames[i] = to;
    if (folded.remove(from)) folded.add(to);
    for (final v in servers) {
      if (v.group == from) v.group = to;
    }
    return true;
  }

  /// 删除分组：里面的服务器移到默认分组，不会被删除
  void removeGroup(String g) {
    if (g.isEmpty) return;
    for (final v in servers) {
      if (v.group == g) v.group = '';
    }
    groupNames.remove(g);
  }

  /// 把服务器移到分组 [group] 里 [near] 的前面或后面；没有 [near] 时放在最后
  void moveServer(Vps v, String group, {Vps? near, bool after = true}) {
    if (near == v || !servers.remove(v)) return;
    v.group = group;
    final i = near == null ? -1 : servers.indexOf(near);
    servers.insert(i < 0 ? servers.length : after ? i + 1 : i, v);
  }

  /// 把分组 [g] 移到 [near] 的前面或后面
  void moveGroup(String g, String near, {required bool after}) {
    if (g == near || !groupNames.contains(near) || !groupNames.remove(g)) return;
    groupNames.insert(groupNames.indexOf(near) + (after ? 1 : 0), g);
  }
}
