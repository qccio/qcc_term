import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../i18n/i18n.dart';
import '../model/store.dart';
import '../net/kernel.dart';
import '../net/qssl.dart';
import 'dialogs.dart';

/// 新建分组。返回名称；取消或重名返回 null。
Future<String?> newGroup(BuildContext c, AppStore store) async {
  final n = await askText(c, tr('新建分组'), label: tr('分组名称'));
  if (n == null) return null;
  if (!store.addGroup(n)) {
    if (c.mounted) toast(c, tr('已经有同名的分组'));
    return null;
  }
  await store.save();
  return AppStore.groupKey(n);
}

/// 不用拖动，从菜单选择分组。
Future<void> moveToGroup(BuildContext c, AppStore store, Vps v) async {
  const create = '\n'; // 分组名称是单行输入，不会与它相同
  final g = await showDialog<String>(
      context: c,
      builder: (d) => SimpleDialog(title: Text(tr('把 {0} 移到', [v.title])), children: [
            for (final x in {'', ...store.groupNames})
              SimpleDialogOption(
                  onPressed: () => Navigator.pop(d, x),
                  child: Row(children: [Expanded(child: Text(AppStore.groupTitle(x), overflow: TextOverflow.ellipsis)), if (x == v.group) const Icon(Icons.check, size: 18)])),
            SimpleDialogOption(onPressed: () => Navigator.pop(d, create), child: Text(tr('新建分组…'))),
          ]));
  if (g == null || !c.mounted) return;
  final to = g == create ? await newGroup(c, store) : g;
  if (to == null || to == v.group) return;
  store.moveServer(v, to);
  await store.save();
}

/// 拖动的分组
class _Group {
  final String name;
  const _Group(this.name);
}

/// 服务器列表：分组可以收起、排序；服务器拖到别的分组，或在组内上下移动。
class ServerList extends StatefulWidget {
  final AppStore store;
  final bool Function(Vps v) online;

  /// 需要注意的服务器：分组收起时在标题上提示
  final bool Function(Vps v) warn;
  final void Function(List<Vps> list) onLogin;
  final Widget Function(Vps v) row;
  const ServerList({super.key, required this.store, required this.online, required this.warn, required this.onLogin, required this.row});
  @override
  State<ServerList> createState() => _ServerListState();
}

class _ServerListState extends State<ServerList> {
  final _scroll = ScrollController();
  Timer? _timer;
  double _speed = 0;

  /// 松开后的落点：服务器 / 分组整体（Vps / _Group 的名称 / 分组标题），以及在它的前面还是后面
  Object? _at;
  bool _after = true;

  AppStore get _store => widget.store;

  @override
  void dispose() {
    _timer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  void _mark(Object? at, [bool after = true]) {
    if (mounted && (_at != at || _after != after)) {
      setState(() {
        _at = at;
        _after = after;
      });
    }
  }

  void _unmark(Object at) {
    if (_at == at) _mark(null);
  }

  // ---- 拖到上下边缘时自动滚动 ----

  void _update(DragUpdateDetails d) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final y = box.globalToLocal(d.globalPosition).dy, h = box.size.height;
    _speed = y < 36 ? -8 : y > h - 36 ? 8 : 0;
    if (_speed != 0) _timer ??= Timer.periodic(const Duration(milliseconds: 16), (_) => _tick());
  }

  void _tick() {
    if (_speed == 0 || !_scroll.hasClients) return _stop();
    final p = _scroll.position;
    _scroll.jumpTo((p.pixels + _speed).clamp(p.minScrollExtent, p.maxScrollExtent));
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    _speed = 0;
  }

  void _end() {
    _stop();
    _mark(null);
  }

  Widget _drag<T extends Object>(T data, String title, IconData icon, Widget child) {
    final cs = Theme.of(context).colorScheme;
    return _RowDraggable<T>(
        data: data,
        maxSimultaneousDrags: 1,
        dragAnchorStrategy: pointerDragAnchorStrategy, // 落点按指针的位置计算
        onDragUpdate: _update,
        onDragEnd: (_) => _end(),
        feedback: Padding(
            padding: const EdgeInsets.only(left: 12, top: 8),
            child: Material(
                elevation: 6,
                borderRadius: BorderRadius.circular(6),
                color: cs.surfaceContainerHighest,
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 200),
                    child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [Icon(icon, size: 16), const SizedBox(width: 8), Flexible(child: Text(title, overflow: TextOverflow.ellipsis))]))))),
        childWhenDragging: Opacity(opacity: .35, child: child),
        child: child);
  }

  /// 指针在 [c] 的下半部分
  bool _lower(BuildContext c, Offset global) {
    final box = c.findRenderObject()! as RenderBox;
    return box.globalToLocal(global).dy > box.size.height / 2;
  }

  /// 落点的横线。画在内容上面，不会让列表跳动
  Widget _line(Object key, Widget child) {
    final side = BorderSide(width: 2, color: Theme.of(context).colorScheme.primary);
    return DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(border: _at != key ? null : _after ? Border(bottom: side) : Border(top: side)),
        child: child);
  }

  Widget _server(Vps v) => DragTarget<Vps>(
      key: ValueKey(v.admin),
      onWillAcceptWithDetails: (d) => d.data != v,
      onMove: (d) {
        if (d.data != v) _mark(v, _lower(_keyOf(v).currentContext ?? context, d.offset));
      },
      onLeave: (_) => _unmark(v),
      onAcceptWithDetails: (d) {
        _store.moveServer(d.data, v.group, near: v, after: _after);
        _store.save();
      },
      builder: (_, _, _) => KeyedSubtree(key: _keyOf(v), child: _line(v, _drag<Vps>(v, v.title, Icons.dns_outlined, widget.row(v)))));

  final Map<Object, GlobalKey> _keys = {};
  GlobalKey _keyOf(Object o) => _keys[o] ??= GlobalKey();

  /// 分组标题：点击收起或展开；服务器拖到标题上 = 放到这一组的最后
  Widget _header(String g, List<Vps> list, ColorScheme cs) {
    final fold = _store.folded.contains(g), key = 'head $g', on = list.where(widget.online).length;
    return DragTarget<Vps>(
        onWillAcceptWithDetails: (_) => true,
        onMove: (_) => _mark(key),
        onLeave: (_) => _unmark(key),
        onAcceptWithDetails: (d) {
          _store.moveServer(d.data, g);
          _store.save();
        },
        builder: (_, _, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Material(
                  color: _at == key ? cs.primaryContainer : cs.surfaceContainerHigh,
                  child: _drag<_Group>(
                      _Group(g),
                      AppStore.groupTitle(g),
                      Icons.folder_outlined,
                      InkWell(
                          onTap: () {
                            if (!_store.folded.remove(g)) _store.folded.add(g);
                            _store.save();
                          },
                          child: Row(children: [
                            const SizedBox(width: 6),
                            Icon(fold ? Icons.chevron_right : Icons.expand_more, size: 18, color: cs.primary),
                            const SizedBox(width: 2),
                            Expanded(child: Text(AppStore.groupTitle(g), overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: .4, color: cs.onSurface))),
                            if (fold && list.any(widget.warn)) const Icon(Icons.warning_amber_rounded, size: 16, color: Colors.amber),
                            Text(' $on/${list.length}', style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                            IconButton(
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.login, size: 16),
                                tooltip: tr('登录整组（只输一次密码）'),
                                onPressed: on == list.length ? null : () => widget.onLogin(list)),
                            PopupMenuButton<String>(
                                tooltip: tr('分组操作'),
                                icon: const Icon(Icons.more_vert, size: 18),
                                onSelected: (a) => a == 'name' ? _rename(g) : _remove(g, list),
                                itemBuilder: (_) => [
                                      PopupMenuItem(value: 'name', child: Text(tr('重命名…'))),
                                      if (g.isNotEmpty) PopupMenuItem(value: 'del', child: Text(tr('删除分组…'))),
                                    ]),
                          ])))),
              if (list.isEmpty && !fold) Padding(padding: const EdgeInsets.fromLTRB(26, 2, 12, 10), child: Text(tr('把服务器拖到这里'), style: TextStyle(fontSize: 12, color: cs.outline))),
            ]));
  }

  /// 一个分组：标题和里面的服务器。拖动分组时，以整组的上下半部分决定放在前面还是后面
  Widget _section(String g, List<Vps> list, ColorScheme cs) => DragTarget<_Group>(
      key: ValueKey('group $g'),
      onWillAcceptWithDetails: (d) => d.data.name != g,
      onMove: (d) {
        if (d.data.name != g) _mark('group $g', _lower(_keyOf('group $g').currentContext ?? context, d.offset));
      },
      onLeave: (_) => _unmark('group $g'),
      onAcceptWithDetails: (d) {
        _store.moveGroup(d.data.name, g, after: _after);
        _store.save();
      },
      builder: (_, _, _) => KeyedSubtree(
          key: _keyOf('group $g'),
          child: _line(
              'group $g',
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Divider(height: 1, thickness: 1, color: cs.outlineVariant),
                _header(g, list, cs),
                if (!_store.folded.contains(g))
                  for (final v in list) _server(v),
              ]))));

  Future<void> _rename(String g) async {
    final n = await askText(context, tr('重命名分组'), initial: AppStore.groupTitle(g), label: tr('分组名称'));
    if (n == null) return;
    if (_store.renameGroup(g, n)) return _store.save();
    if (mounted) toast(context, tr('已经有同名的分组'));
  }

  Future<void> _remove(String g, List<Vps> list) async {
    if (list.isNotEmpty && !await confirm(context, tr('删除分组 {0}？', [g]), tr('里面的服务器不会删除，会移到“默认”分组。'), action: tr('删除'))) return;
    _store.removeGroup(g);
    await _store.save();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 不用按需构建的列表：正在拖动的那一行滚出画面时也不能被销毁
    return SingleChildScrollView(
        controller: _scroll,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (_store.servers.isEmpty) Padding(padding: const EdgeInsets.all(16), child: Text(tr('点 + 部署或添加第一台 VPS'))),
          for (final e in _store.groups.entries) _section(e.key, e.value, cs),
          const SizedBox(height: 24),
        ]));
  }
}

/// 列表里的内核标记；点击查看详情。
class KernelMark extends StatelessWidget {
  final KernelInfo info;
  final VoidCallback onTap;
  const KernelMark({super.key, required this.info, required this.onTap});
  @override
  Widget build(BuildContext context) {
    final color = info.advise ? Colors.amber : Theme.of(context).colorScheme.outline;
    return InkWell(
        onTap: onTap,
        child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(info.state == KernelState.reboot ? Icons.restart_alt : Icons.shield_outlined, size: 14, color: color),
              const SizedBox(width: 4),
              Flexible(child: Text(info.label, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: color))),
            ])));
  }
}

/// 内核检查详情。打开时重新检查一次。
Future<void> showKernel(BuildContext c, Vps v, KernelInfo? last, Future<KernelInfo> Function({required bool refresh}) check) =>
    showDialog<void>(context: c, builder: (_) => _KernelDialog(v, last, check));

class _KernelDialog extends StatefulWidget {
  final Vps v;
  final KernelInfo? last;
  final Future<KernelInfo> Function({required bool refresh}) check;
  const _KernelDialog(this.v, this.last, this.check);
  @override
  State<_KernelDialog> createState() => _KernelDialogState();
}

class _KernelDialogState extends State<_KernelDialog> {
  late KernelInfo? _k = widget.last;
  bool _busy = false;
  String? _err;

  @override
  void initState() {
    super.initState();
    _run(false);
  }

  Future<void> _run(bool refresh) async {
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      _k = await widget.check(refresh: refresh);
    } on GwError catch (e) {
      _err = e.message;
    }
    if (mounted) setState(() => _busy = false);
  }

  String _say(KernelInfo k) => switch (k.state) {
        KernelState.ok => tr('正在运行最新的内核，不需要处理。'),
        KernelState.update => tr('软件源里有更新的内核。建议安排时间安装并重启。'),
        KernelState.reboot => k.otherReboot ? tr('系统提示需要重启，更新过的组件才会生效。内核本身是最新的。') : tr('新内核已经安装，但还在运行旧内核。重启后，新内核里的安全修复才会生效。'),
        KernelState.stale => tr('服务器超过 7 天没有更新软件源信息，不能确定内核是否最新。请点“更新软件源并检查”。'),
        KernelState.unknown => k.container ? tr('这是容器，内核由服务商的宿主机提供，不能自己更新。') : tr('没有找到与正在运行的内核对应的软件包，无法判断。内核可能由服务商提供。'),
      };

  @override
  Widget build(BuildContext context) {
    final k = _k, cs = Theme.of(context).colorScheme;
    Widget row(String a, String b) => Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [SizedBox(width: 130, child: Text(a, style: TextStyle(color: cs.onSurfaceVariant))), Expanded(child: SelectableText(b))]));
    final at = k?.listed?.toLocal().toString();
    return AlertDialog(
        title: Text(tr('{0} 的内核', [widget.v.title])),
        content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(height: 12, child: Align(alignment: Alignment.topCenter, child: _busy ? const LinearProgressIndicator() : null)),
              if (_err != null) Padding(padding: const EdgeInsets.only(bottom: 10), child: SelectableText(_err!, style: TextStyle(color: cs.error))),
              if (k == null && _busy) Text(tr('正在检查…')),
              if (k != null) ...[
                Text(_say(k), style: TextStyle(color: k.advise ? Colors.amber : null)),
                const SizedBox(height: 12),
                row(tr('正在运行'), k.running),
                if (k.installed.isNotEmpty) row(tr('已安装的最新版'), k.installed),
                if (k.available.isNotEmpty) row(tr('可以安装'), k.security ? tr('{0}（安全更新）', [k.available]) : k.available),
                if (at != null) row(tr('软件源信息'), at.substring(0, 16)),
                if (k.command.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(tr('在终端执行：')),
                  Row(children: [
                    Expanded(child: SelectableText(k.command, style: const TextStyle(fontFamily: 'Menlo', fontFamilyFallback: ['Consolas', 'monospace']))),
                    IconButton(
                        icon: const Icon(Icons.copy, size: 18),
                        tooltip: tr('复制'),
                        onPressed: () async {
                          await Clipboard.setData(ClipboardData(text: k.command));
                          if (context.mounted) toast(context, tr('已复制'));
                        }),
                  ]),
                  const SizedBox(height: 8),
                  Text(tr('重启会中断这台服务器上的所有服务。请先确认这些服务会随系统自动启动，并准备好服务商的网页控制台，以防重启后无法连接。同类节点请一台一台重启。'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                  if (!k.gatewayStarts) Padding(padding: const EdgeInsets.only(top: 8), child: Text(tr('注意：没有确认到网关会随系统自动启动。重启前先执行 systemctl enable qcc-gateway，否则重启后 Qcc_term 可能连不上。'), style: TextStyle(color: cs.error))),
                ],
              ],
            ]))),
        actions: [
          TextButton(onPressed: _busy ? null : () => _run(true), child: Text(tr('更新软件源并检查'))),
          FilledButton(onPressed: () => Navigator.pop(context), child: Text(tr('完成'))),
        ]);
  }
}

/// 鼠标移动超过 6 像素才算拖动。系统默认是 1 像素，点击时手稍微一抖就会变成拖动，选不中服务器。
class _RowDraggable<T extends Object> extends Draggable<T> {
  const _RowDraggable({super.key, required super.data, required super.feedback, required super.child, super.childWhenDragging, super.maxSimultaneousDrags, super.dragAnchorStrategy, super.onDragUpdate, super.onDragEnd});
  @override
  MultiDragGestureRecognizer createRecognizer(GestureMultiDragStartCallback onStart) => _RowDragRecognizer()..onStart = onStart;
}

class _RowDragRecognizer extends MultiDragGestureRecognizer {
  _RowDragRecognizer() : super(debugOwner: null, supportedDevices: const {PointerDeviceKind.mouse, PointerDeviceKind.trackpad, PointerDeviceKind.stylus}, allowedButtonsFilter: (b) => b == kPrimaryButton);
  @override
  MultiDragPointerState createNewPointerState(PointerDownEvent event) => _RowDragState(event.position, event.kind, gestureSettings);
  @override
  String get debugDescription => 'server row drag';
}

class _RowDragState extends MultiDragPointerState {
  _RowDragState(super.initialPosition, super.kind, super.gestureSettings);
  @override
  void checkForResolutionAfterMove() {
    if (pendingDelta!.distance > 6) resolve(GestureDisposition.accepted);
  }

  @override
  void accepted(GestureMultiDragStartCallback starter) => starter(initialPosition);
}
