import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qcc_core/qcc_core.dart';
import 'package:xterm/xterm.dart';

import '../model/session.dart';
import '../model/store.dart';
import '../model/vault.dart';
import '../net/bridge.dart';
import '../net/conn.dart';
import '../net/deploy.dart';
import '../net/qssl.dart';
import '../net/update.dart';
import 'deploy.dart';
import 'dialogs.dart';
import 'files_panel.dart';
import 'gateway.dart';
import 'identity.dart';

class HomePage extends StatefulWidget {
  final AppStore store;
  final Vault vault;
  final String? problem;
  const HomePage({super.key, required this.store, required this.vault, this.problem});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final Map<String, VpsSession> _sessions = {}; // adminId → 会话
  final Map<String, LocalBridge> _bridges = {}; // adminId|映射名称 → 本机入口
  final Set<String> _outdated = {}; // 网关有新版本的服务器
  Vps? _cur;
  ShellTab? _tab;
  Timer? _clock;

  AppStore get _store => widget.store;

  @override
  void initState() {
    super.initState();
    _store.addListener(_refresh);
    widget.vault.addListener(_refresh);
    _clock = Timer.periodic(const Duration(seconds: 30), (_) => _refresh()); // 剩余时间
  }

  @override
  void dispose() {
    _clock?.cancel();
    _store.removeListener(_refresh);
    widget.vault.removeListener(_refresh);
    for (final s in _sessions.values) {
      s.removeListener(_refresh);
      s.disconnect();
    }
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  VpsSession _of(Vps v) => _sessions.putIfAbsent(v.admin, () => VpsSession(v)..addListener(_refresh));

  /// 登录一台或多台：同一张证书只输入一次密码。
  Future<bool> _login(List<Vps> list) async {
    final byCert = <String, List<Vps>>{};
    for (final v in list) {
      if (widget.vault.of(v.cert) == null) {
        if (!mounted) return false;
        final c = await pickCert(context, widget.vault, '选择 ${v.title} 的登录证书');
        if (c == null) return false;
        v.cert = c;
        await _store.save();
      }
      (byCert[v.cert] ??= []).add(v);
    }
    var all = list.isNotEmpty;
    for (final g in byCert.entries) {
      if (!mounted) return false;
      final k = await askUnlock(context, widget.vault, g.key, '登录 ${g.value.map((v) => v.title).join('、')}');
      all = k != null && await _connect(k, g.value) && all;
    }
    return all;
  }

  /// 私钥先派生好再发起握手，全部签完立即擦除。
  Future<bool> _connect(QccKeyPair k, List<Vps> list) async {
    var all = true;
    final sk = k.secretKeyCopy;
    final me = GwIdentity(k.address, QccMLDSA87.hexToBytes(k.publicKeyHex), (m) => QccMLDSA87.signSync(sk, m));
    try {
      await Future.wait([
        for (final v in list)
          () async {
            try {
              await _of(v).connect(me, _store.ttlMinutes);
              unawaited(_checkVersion(v));
              if (mounted && (_cur == null || list.length == 1)) setState(() => _select(v));
            } on GwError catch (e) {
              all = false;
              if (mounted) toast(context, '${v.title}：${_of(v).message.isEmpty ? e.message : _of(v).message}');
            }
          }()
      ]);
    } finally {
      sk.fillRange(0, sk.length, 0);
      k.wipe();
    }
    return all;
  }

  /// 更换登录证书：用现有登录放入新公钥 → 用新证书登录成功 → 才改用它，并询问是否从服务器删除旧的。任何一步失败，旧证书仍然可用。
  Future<void> _changeCert(Vps v) async {
    final old = v.cert, to = await pickCert(context, widget.vault, '更换 ${v.title} 的登录证书', current: old);
    if (to == null || to == old || !mounted) return;
    final s = _of(v), c = s.fileConn;
    if (c == null || !s.online) {
      if (!await confirm(context, '服务器没有连接', '现在只改变本机使用的证书。服务器上必须已经有它的公钥（qccgw add），否则无法登录。\n\n建议取消，先登录再更换：Qcc_term 会自动把新公钥放到服务器。', action: '仍然更改')) return;
      v.cert = to;
      return _store.save();
    }
    final key = await publicKeyOf(context, widget.vault, to);
    if (key == null || !mounted) return;
    final k = await askUnlock(context, widget.vault, to, '用新证书登录 ${v.title}。打开的终端会重新开始');
    if (k == null) return;
    try {
      await authorizeKey(c, key, widget.vault.of(to)!.fileName, to);
    } on GwError catch (e) {
      k.wipe();
      if (mounted) await confirm(context, '没有更换证书', e.message, action: '知道了');
      return;
    }
    if (!await _connect(k, [v])) {
      if (mounted) await confirm(context, '没有更换证书', '用新证书登录没有成功，继续使用原来的证书。\n\n${s.message}', action: '知道了');
      return;
    }
    v.cert = to;
    await _store.save();
    if (!mounted || old.isEmpty) return;
    if (!await confirm(context, '已改用新证书', '是否从服务器删除旧证书 ${widget.vault.of(old)?.name ?? old}？删除后它不能再登录这台服务器。如果还有别的电脑或同事在用它，请保留。', action: '从服务器删除')) return;
    try {
      final n = s.fileConn;
      if (n == null) throw GwError(0, '没有连接');
      final (rc, out) = await runRoot(n, 'qccgw remove $old');
      if (rc != 0) throw GwError(GwError.io, out);
      if (mounted) toast(context, '旧证书已从服务器删除');
    } on GwError catch (e) {
      if (mounted) await confirm(context, '旧证书没有删除', '${e.message}\n\n可以在终端执行：qccgw remove $old', action: '知道了');
    }
  }

  void _select(Vps v) {
    _cur = v;
    final t = _of(v).tabs;
    _tab = t.isEmpty ? null : t.last;
  }

  bool _full() {
    if (_store.servers.length < AppStore.maxServers) return false;
    toast(context, '最多 ${AppStore.maxServers} 台 VPS');
    return true;
  }

  /// SSH 部署 → 用 QCC-SSL 登录 → 更换 root 密码。
  Future<void> _deploy() async {
    if (_full()) return;
    final cert = await pickCert(context, widget.vault, '新服务器使用哪张登录证书');
    if (cert == null || !mounted) return;
    final key = await publicKeyOf(context, widget.vault, cert);
    if (key == null || !mounted) return;
    final v = await showDeploy(context, keyFile: key, keyName: widget.vault.of(cert)!.fileName, cert: cert, defaultName: _store.newName());
    if (v == null || !mounted) return;
    // 同一台服务器重装过：旧身份已经失效。只有用户亲自重新部署才会替换，平时身份不符一律拒绝连接
    for (final old in [for (final x in _store.servers) if (x.host == v.host && x.port == v.port) x]) {
      _drop(old);
    }
    // 先保存：即使这次没有登录，服务器也已经部署好，不能丢失它的身份
    _store.servers.add(v);
    await _store.save();
    if (!mounted || !await _login([v]) || !mounted) return;
    await _rootPassword(v);
  }

  Future<void> _rootPassword(Vps v) async {
    final p = await askNewRootPassword(context, v.title), c = _of(v).fileConn;
    if (p == null) return;
    try {
      if (c == null) throw GwError(0, '没有连接，密码没有更换');
      await changePassword(c, 'root', p);
      if (mounted) toast(context, 'root 密码已更换');
    } on GwError catch (e) {
      if (mounted) await confirm(context, '密码可能没有更换', '${e.message}\n\n请在终端执行 passwd 重新设置。', action: '知道了');
    }
  }

  /// 关闭：停止 SSH → 断开重连一次，证明没有 SSH 也能登录 → 用户确认后永久关闭；否则 10 分钟后服务器自动恢复。
  Future<void> _ssh(Vps v) async {
    final s = _of(v);
    Future<(int, String)> run(String a) async {
      final c = s.fileConn;
      if (c == null) throw GwError(0, '没有连接');
      return runRoot(c, 'qccgw ssh $a');
    }

    try {
      final (_, st) = await run('status');
      if (!mounted) return;
      final a = await showDialog<String>(
          context: context,
          builder: (c) => AlertDialog(title: Text('${v.title} 的 SSH'), content: SelectableText(st), actions: [
                TextButton(onPressed: () => Navigator.pop(c), child: const Text('取消')),
                OutlinedButton(onPressed: () => Navigator.pop(c, 'on'), child: const Text('打开 SSH')),
                FilledButton(onPressed: () => Navigator.pop(c, 'off'), child: const Text('关闭 SSH')),
              ]));
      if (a == null) return;
      final (rc, out) = await run(a);
      if (rc != 0) throw GwError(GwError.io, out);
      if (a == 'on') {
        if (mounted) toast(context, 'SSH 已打开');
        return;
      }
      final ok = await s.verifyReconnect();
      if (!mounted) return;
      if (!ok) throw GwError(0, 'SSH 已停止，但重新连接服务器没有成功。不要做其他操作，10 分钟后 SSH 会自动恢复');
      if (!await confirm(context, 'SSH 已停止，Qcc_term 重新连接成功', '现在永久关闭 SSH 吗？之后只能用 Qcc_term 登录；网关出故障时，从服务商的网页控制台登录，执行 qccgw ssh on。\n\n选择取消，SSH 会在 10 分钟后自动恢复。', action: '永久关闭')) return;
      final (r2, o2) = await run('confirm');
      if (r2 != 0) throw GwError(GwError.io, o2);
      if (mounted) toast(context, 'SSH 已关闭');
    } on GwError catch (e) {
      if (mounted) await confirm(context, 'SSH 开关', e.message, action: '知道了');
    }
  }

  void _drop(Vps v) {
    for (final k in [for (final k in _bridges.keys) if (k.startsWith('${v.admin}|')) k]) {
      _bridges.remove(k)?.close();
    }
    final s = _sessions.remove(v.admin);
    s?.removeListener(_refresh);
    s?.disconnect();
    _store.servers.remove(v);
    if (_cur == v) _cur = _tab = null;
  }

  Future<void> _add() async {
    if (_full()) return;
    final cert = await pickCert(context, widget.vault, '这台服务器使用哪张登录证书');
    if (cert == null || !mounted) return;
    final key = await publicKeyOf(context, widget.vault, cert);
    if (key == null || !mounted) return;
    final v = await askServer(context, _store, command: authorizeCommand(key, widget.vault.of(cert)!.fileName), onExport: () => exportPublicKey(context, widget.vault, cert));
    if (v == null) return;
    v.cert = cert;
    _store.servers.add(v);
    await _store.save();
    if (mounted) await _login([v]);
  }

  Future<void> _vpsMenu(Vps v, String a) async {
    switch (a) {
      case 'login':
        await _login([v]);
      case 'off':
        if (_of(v).tabs.every((t) => t.ended) || await confirm(context, '断开 ${v.title}？', '打开的终端会在服务器上保留 10 分钟，期间重新登录可以接回。', action: '断开')) _of(v).disconnect();
      case 'edit':
        final h = v.host, p = v.port;
        if (!await editServer(context, v)) return;
        if (v.name.isEmpty) v.name = _store.newName();
        await _store.save();
        if (mounted && (v.host != h || v.port != p) && _of(v).online) toast(context, '新地址在下次连接时使用；当前连接不受影响');
      case 'cert':
        await _changeCert(v);
      case 'del':
        if (!await confirm(context, '从列表删除 ${v.title}？', '只删除本机记录。服务器上仍有你的公钥，需要在服务器上执行：\nqccgw remove ${v.cert.isEmpty ? '证书地址' : v.cert}', action: '删除', danger: true)) return;
        _drop(v);
        await _store.save();
      case 'root':
        await _rootPassword(v);
      case 'ssh':
        await _ssh(v);
      case 'gw':
        _gateway(v);
    }
  }

  void _gateway(Vps v) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => GatewayPage(session: _of(v), vault: widget.vault, onSsh: () => _ssh(v), onLogin: () => _login([v]), bridges: _bridges))).then((_) => _checkVersion(v));

  /// 登录后在后台查一次版本；查不到就不提示。
  Future<void> _checkVersion(Vps v) async {
    try {
      final c = _of(v).fileConn, to = await GatewayUpdate.latest();
      if (c == null || to == null) return;
      final old = GatewayUpdate.newer(to, await GatewayUpdate.installed(c));
      if (mounted) setState(() => old ? _outdated.add(v.admin) : _outdated.remove(v.admin));
    } on GwError catch (_) {}
  }

  Color _dot(VpsSession? s) => switch (s?.state) { LinkState.online => Colors.greenAccent, LinkState.connecting || LinkState.reconnecting => Colors.amber, _ => Colors.grey };

  /// 列表里不显示 IP，只显示状态和证书
  String _status(Vps v) {
    final t = switch (_sessions[v.admin]?.state) { LinkState.online => '已连接', LinkState.connecting => '正在登录', LinkState.reconnecting => '正在重连', _ => '未连接' };
    return '$t · ${widget.vault.of(v.cert)?.name ?? '未选择证书'}';
  }

  Widget _sidebar(ColorScheme cs) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 4, 4),
            child: Row(children: [
              const Expanded(child: Text('VPS', style: TextStyle(fontWeight: FontWeight.w600))),
              PopupMenuButton<bool>(
                  icon: const Icon(Icons.add, size: 20),
                  tooltip: '添加 VPS',
                  onSelected: (d) => d ? _deploy() : _add(),
                  itemBuilder: (_) => const [PopupMenuItem(value: true, child: Text('部署新 VPS（root 密码）…')), PopupMenuItem(value: false, child: Text('添加已安装的服务器…'))]),
              IconButton(
                  icon: const Icon(Icons.settings, size: 18),
                  tooltip: '设置',
                  onPressed: () => showSettings(context, _store, widget.vault, onCreate: () => createCert(context, widget.vault), onPublic: (x) => exportPublicKey(context, widget.vault, x), onExport: (x) => exportLoginFile(context, widget.vault, x), onRemove: (x) async {
                        for (final s in _sessions.values) {
                          if (s.vps.cert == x) s.disconnect();
                        }
                        await widget.vault.remove(x);
                      })),
            ])),
        Expanded(
            child: ListView(children: [
          if (_store.servers.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('点 + 部署或添加第一台 VPS')),
          for (final g in _store.groups.entries) ...[
            Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
                child: Row(children: [
                  Expanded(child: Text(g.key, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
                  IconButton(
                      icon: const Icon(Icons.login, size: 16),
                      tooltip: '登录整组（只输一次密码）',
                      onPressed: () => _login([for (final v in g.value) if (_of(v).state == LinkState.offline) v])),
                ])),
            for (final v in g.value)
              ListTile(
                  dense: true,
                  selected: v == _cur,
                  selectedTileColor: cs.surfaceContainerHighest,
                  contentPadding: const EdgeInsets.only(left: 12, right: 0),
                  minLeadingWidth: 8,
                  leading: Icon(Icons.circle, size: 10, color: _dot(_sessions[v.admin])),
                  title: Text(v.title, overflow: TextOverflow.ellipsis),
                  subtitle: Text(_status(v), overflow: TextOverflow.ellipsis),
                  trailing: PopupMenuButton<String>(
                      tooltip: '操作',
                      icon: const Icon(Icons.more_vert, size: 18),
                      onSelected: (a) => _vpsMenu(v, a),
                      itemBuilder: (_) => [
                            _of(v).state == LinkState.offline ? const PopupMenuItem(value: 'login', child: Text('登录…')) : const PopupMenuItem(value: 'off', child: Text('断开')),
                            if (_of(v).online) const PopupMenuItem(value: 'gw', child: Text('网关设置…')),
                            if (_of(v).online) const PopupMenuItem(value: 'root', child: Text('更换 root 密码…')),
                            if (_of(v).online) const PopupMenuItem(value: 'ssh', child: Text('SSH 开关…')),
                            const PopupMenuItem(value: 'edit', child: Text('编辑名称、地址…')),
                            const PopupMenuItem(value: 'cert', child: Text('更换登录证书…')),
                            const PopupMenuItem(value: 'del', child: Text('删除…')),
                          ]),
                  onTap: () => setState(() => _select(v))),
          ],
        ])),
      ]);

  /// 终端右键菜单。
  Future<void> _termMenu(TapDownDetails d, ShellTab t) async {
    final box = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final sel = t.controller.selection, text = sel == null ? '' : t.terminal.buffer.getText(sel);
    final a = await showMenu<String>(context: context, position: RelativeRect.fromRect(d.globalPosition & Size.zero, Offset.zero & box.size), items: [
      PopupMenuItem(value: 'copy', enabled: text.isNotEmpty, child: const Text('复制')),
      PopupMenuItem(value: 'paste', enabled: !t.ended, child: const Text('粘贴')),
    ]);
    if (a == 'copy') {
      await Clipboard.setData(ClipboardData(text: text));
      t.controller.clearSelection();
    } else if (a == 'paste') {
      final c = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (c != null && c.isNotEmpty) t.terminal.paste(c);
    }
  }

  /// 没有连接时盖住终端：说明原因，避免以为还能输入。画面保留在下面。
  Widget _covered(ColorScheme cs, Vps v, VpsSession s, ShellTab t, Widget child) {
    if (s.online || t.ended) return child;
    final off = s.state == LinkState.offline;
    return Stack(fit: StackFit.expand, children: [
      ExcludeFocus(child: child),
      ColoredBox(
          color: Colors.black54,
          child: Center(
              child: Card(
                  child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 20),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        if (off) Icon(Icons.link_off, color: cs.error) else const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
                        const SizedBox(height: 12),
                        Text(off ? '连接已断开' : s.state == LinkState.connecting ? '正在登录…' : '连接中断，正在自动重连…'),
                        if (s.message.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 6), child: Text(s.message, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
                        if (off) Padding(padding: const EdgeInsets.only(top: 14), child: FilledButton(onPressed: () => _login([v]), child: const Text('重新登录'))),
                      ]))))),
    ]);
  }

  Widget _main(ColorScheme cs) {
    final v = _cur;
    if (v == null) return const Center(child: Text('选择或添加一台 VPS'));
    final s = _of(v);
    if (_tab == null || !s.tabs.contains(_tab)) _tab = s.tabs.isEmpty ? null : s.tabs.last;
    final t = _tab, user = t?.user ?? (s.users.isEmpty ? null : s.users.first);
    final left = s.expiresAt?.difference(DateTime.now()).inMinutes;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
          height: 38,
          color: cs.surfaceContainer,
          child: Row(children: [
            Expanded(
                child: ListView(scrollDirection: Axis.horizontal, children: [
              for (final (i, x) in s.tabs.indexed)
                InkWell(
                    onTap: () => setState(() => _tab = x),
                    child: Container(
                        alignment: Alignment.center,
                        padding: const EdgeInsets.only(left: 12),
                        decoration: BoxDecoration(color: x == t ? cs.surfaceContainerHighest : null, border: Border(bottom: BorderSide(width: 2, color: x == t ? cs.primary : Colors.transparent))),
                        child: Row(children: [
                          Text('${i + 1} ${x.user}', style: TextStyle(fontSize: 13, color: x.ended ? cs.onSurfaceVariant : null)),
                          IconButton(
                              icon: const Icon(Icons.close, size: 14),
                              tooltip: '关闭终端',
                              onPressed: () async {
                                if (x.ended || await confirm(context, '关闭终端？', '里面正在运行的程序会被结束。', action: '关闭')) s.closeShell(x);
                              }),
                        ]))),
              if (s.online)
                PopupMenuButton<String>(
                    tooltip: '新终端',
                    icon: const Icon(Icons.add, size: 18),
                    onSelected: (u) async {
                      await s.openShell(u);
                      if (mounted && s.tabs.isNotEmpty) setState(() => _tab = s.tabs.last);
                    },
                    itemBuilder: (_) => [for (final u in s.users) PopupMenuItem(value: u, child: Text(u))]),
            ])),
            if (s.online) _outdated.contains(v.admin)
                ? TextButton.icon(onPressed: () => _gateway(v), icon: const Icon(Icons.system_update_alt, size: 16), label: const Text('有新版本', style: TextStyle(fontSize: 12)))
                : IconButton(icon: const Icon(Icons.tune, size: 18), tooltip: '网关设置', onPressed: () => _gateway(v)),
            if (s.online && left != null)
              Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: Text('会话剩余 ${left < 60 ? '$left 分钟' : '${left ~/ 60} 小时 ${left % 60} 分'}', style: TextStyle(fontSize: 12, color: left < 5 ? cs.error : cs.onSurfaceVariant))),
          ])),
      if (s.state != LinkState.online)
        Container(
            color: cs.surfaceContainerHigh,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(children: [
              Expanded(
                  child: Text(switch (s.state) {
                LinkState.connecting => '正在登录…',
                LinkState.reconnecting => '${s.message}，正在自动重连…',
                _ => s.message.isEmpty ? '未登录' : s.message,
              })),
              if (s.state == LinkState.offline) FilledButton(onPressed: () => _login([v]), child: const Text('登录')),
            ])),
      Expanded(
          child: user == null
              ? const SizedBox()
              : Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  SizedBox(width: 290, child: FilesPanel(key: ValueKey('${v.admin}|$user'), session: s, user: user)),
                  VerticalDivider(width: 1, color: cs.outlineVariant),
                  Expanded(
                      child: t == null
                          ? const Center(child: Text('点 + 打开终端'))
                          : _covered(cs, v, s, t, TerminalView(t.terminal,
                              key: ObjectKey(t),
                              controller: t.controller,
                              autofocus: true,
                              onSecondaryTapDown: (d, _) => _termMenu(d, t),
                              padding: const EdgeInsets.all(6),
                              textStyle: const TerminalStyle(fontSize: 13, fontFamily: 'Menlo', fontFamilyFallback: ['Consolas', 'PingFang SC', 'Microsoft YaHei', 'monospace'])))),
                ])),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.problem != null) return Scaffold(body: Center(child: SelectableText(widget.problem!)));
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
        body: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(width: 230, child: Material(color: cs.surfaceContainerLow, child: _sidebar(cs))),
      VerticalDivider(width: 1, color: cs.outlineVariant),
      Expanded(child: _main(cs)),
    ]));
  }
}
