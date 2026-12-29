import 'package:flutter/material.dart';

import '../i18n/i18n.dart';
import '../net/manage.dart';
import 'dialogs.dart';

/// 修改设置（会要求输入证书密码）；成功返回 true。
typedef Change = Future<bool> Function(String op, Map<String, Object?> args, String what);

/// 概览里的端口列表：识别结果、人工标记、停止程序、禁止外部访问。
/// 旧版网关（没有 level）只显示，不能操作。
class PortList extends StatelessWidget {
  final List<Map<String, dynamic>> ports;
  final int main;
  final bool busy;
  final Change change;
  final VoidCallback reload;
  const PortList({super.key, required this.ports, required this.main, required this.busy, required this.change, required this.reload});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const order = {'bad': 0, 'warn': 1, 'info': 2, 'ok': 3};
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      for (final (scope, title) in [('public', tr('可能从外网访问')), ('lan', tr('只在内网')), ('local', tr('只在本机，外面访问不到'))])
        if (ports.any((p) => p['scope'] == scope)) ...[
          Padding(padding: const EdgeInsets.only(top: 12, bottom: 4), child: Text(title, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
          for (final p in [for (final p in ports) if (p['scope'] == scope) p]..sort((a, b) => (order[a['level']] ?? 9) != (order[b['level']] ?? 9) ? (order[a['level']] ?? 9) - (order[b['level']] ?? 9) : (a['port'] as int) - (b['port'] as int))) _row(context, cs, p),
        ],
    ]);
  }

  static String _name(Map p, int main) => isGateway(p)
      ? p['port'] == main && p['proto'] == 'tcp'
          ? tr('Qcc_Gateway（Qcc_term 的入口，不要关闭）')
          : tr('Qcc_Gateway 端口映射')
      : portProgram(p);

  Widget _row(BuildContext context, ColorScheme cs, Map<String, dynamic> p) {
    final mark = p['mark'] as Map?, stale = p['stale'] == true, blocked = p['blocked'] == true, mine = isGateway(p), known = p['level'] != null;
    final color = switch (p['level']) { 'bad' => cs.error, 'warn' => Colors.amber, 'info' => cs.onSurfaceVariant, _ => Colors.greenAccent };
    final note = [
      if (stale) tr('标记之后换了程序，请重新确认') else if (mark != null) tr('已确认{0}', ['${mark['note']}'.isEmpty ? '' : '：${mark['note']}']),
      if (blocked) tr('已禁止外部访问'),
      if (mark != null && !stale && '${mark['node']}'.isNotEmpty && p['verified'] != true && p['kind'] != '') tr('没有通过 nodeId 签名核对'),
    ].join(' · ');
    return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(children: [
          SizedBox(width: 90, child: Text('${p['proto']} ${p['port']}', style: const TextStyle(fontWeight: FontWeight.w600))),
          if (known && !mine && p['scope'] != 'local')
            SizedBox(
                width: 130,
                child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(border: Border.all(color: color.withValues(alpha: .6)), borderRadius: BorderRadius.circular(10)),
                        child: Text(portKind(p), overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: color)))))
          else if (known && !mine)
            const SizedBox(width: 130),
          Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Tooltip(message: _name(p, main), waitDuration: const Duration(milliseconds: 600), child: Text(_name(p, main), overflow: TextOverflow.ellipsis)),
            if (note.isNotEmpty) Text(note, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: stale ? Colors.amber : cs.onSurfaceVariant)),
          ])),
          if (known && !mine)
            PopupMenuButton<String>(
                enabled: !busy,
                tooltip: tr('操作'),
                icon: const Icon(Icons.more_vert, size: 18),
                onSelected: (a) => _act(context, a, p),
                itemBuilder: (_) => [
                      if (p['scope'] != 'local') PopupMenuItem(value: 'mark', child: Text(mark == null ? tr('标记为已确认…') : tr('重新标记…'))),
                      if (mark != null) PopupMenuItem(value: 'unmark', child: Text(tr('取消标记'))),
                      if (blocked) PopupMenuItem(value: 'unblock', child: Text(tr('恢复外部访问'))) else if (p['scope'] != 'local') PopupMenuItem(value: 'block', child: Text(tr('禁止外部访问…'))),
                      PopupMenuItem(value: 'stop', child: Text(tr('停止程序…'), style: TextStyle(color: cs.error))),
                    ])
          else
            const SizedBox(height: 40),
        ]));
  }

  Future<void> _act(BuildContext c, String a, Map<String, dynamic> p) async {
    final id = {'proto': p['proto'], 'port': p['port']}, who = {...id, 'pid': p['pid'], 'start': p['start']}, name = '${p['proto']} ${p['port']}';
    var done = false;
    switch (a) {
      case 'mark':
        final r = await showDialog<Map<String, Object?>>(context: c, builder: (_) => _MarkDialog(p));
        if (r != null) done = await change('port.mark', {...who, ...r}, tr('标记端口 {0}', [name]));
      case 'unmark':
        done = await change('port.unmark', id, tr('取消标记端口 {0}', [name]));
      case 'unblock':
        done = await change('port.unblock', id, tr('恢复外部访问端口 {0}', [name]));
      case 'block':
        if (await confirm(c, tr('禁止外部访问端口 {0}？', [name]), tr('程序：{0}\n\n· 程序继续运行，这台服务器上的其他程序仍然可以使用它\n· 外面的连接会被防火墙拦住，已经建立的连接也会断开\n· 服务器重启后仍然有效，可以随时恢复', [portProgram(p)]), action: tr('禁止外部访问'))) {
          done = await change('port.block', id, tr('禁止外部访问端口 {0}', [name]));
        }
      case 'stop':
        if ('${p['keep']}'.isNotEmpty) {
          await confirm(c, tr('不能停止'), serverText('${p['keep']}'), action: tr('知道了'));
          return;
        }
        final off = await showDialog<bool>(context: c, builder: (_) => _StopDialog(p));
        if (off != null) done = await change('port.stop', {...who, 'off': off}, tr('停止端口 {0} 上的程序', [name]));
    }
    if (done) reload();
  }
}

/// 停止程序：说明后果，选择重启后是否启动，输入端口号确认。返回“重启后也不启动”；取消返回 null。
class _StopDialog extends StatefulWidget {
  final Map<String, dynamic> p;
  const _StopDialog(this.p);
  @override
  State<_StopDialog> createState() => _StopDialogState();
}

class _StopDialogState extends State<_StopDialog> {
  final _t = TextEditingController();
  bool _off = false;

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.p, cs = Theme.of(context).colorScheme, unit = '${p['unit']}', ok = _t.text.trim() == '${p['port']}';
    return AlertDialog(
        title: Text(tr('停止端口 {0} 上的程序？', ['${p['proto']} ${p['port']}'])),
        content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              SelectableText(portProgram(p), style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              Text(tr('整个程序都会停止，它的其他端口和正在处理的请求也会中断。如果是链节点、邮件或数据库，请先确认现在可以停。'), style: const TextStyle(color: Colors.amber)),
              const SizedBox(height: 10),
              if (unit.isEmpty)
                Text(tr('它不是系统服务：停止后不会自动恢复，需要你自己重新启动；如果有定时任务或守护程序，它可能又被拉起来。'))
              else
                SegmentedButton<bool>(
                    segments: [ButtonSegment(value: false, label: Text(tr('只停止这一次'))), ButtonSegment(value: true, label: Text(tr('重启后也不启动')))],
                    selected: {_off},
                    onSelectionChanged: (v) => setState(() => _off = v.first)),
              const SizedBox(height: 12),
              Text(tr('只是不想让外面访问时，用“禁止外部访问”更安全：程序不会中断。'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              TextField(controller: _t, autofocus: true, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr('输入端口号 {0} 确认', [p['port']])), onChanged: (_) => setState(() {})),
            ]))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('取消'))),
          FilledButton(style: FilledButton.styleFrom(backgroundColor: cs.error, foregroundColor: cs.onError), onPressed: ok ? () => Navigator.pop(context, _off) : null, child: Text(tr('停止程序'))),
        ]);
  }
}

/// 标记端口用途。返回 {kind, note, node}。
class _MarkDialog extends StatefulWidget {
  final Map<String, dynamic> p;
  const _MarkDialog(this.p);
  @override
  State<_MarkDialog> createState() => _MarkDialogState();
}

class _MarkDialogState extends State<_MarkDialog> {
  late final Map? _old = widget.p['mark'] as Map?;
  late String _kind = _old != null ? '${_old['kind']}' : switch (widget.p['kind']) { 'qssl' => 'qssl', 'http' => 'plain', 'tls' => 'tls', 'database' => 'database', _ => 'other' };
  late final _note = TextEditingController(text: '${_old?['note'] ?? ''}'), _node = TextEditingController(text: '${_old?['node'] ?? ''}');

  @override
  void dispose() {
    _note.dispose();
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.p, cs = Theme.of(context).colorScheme;
    return AlertDialog(
        title: Text(tr('确认端口 {0}', ['${p['proto']} ${p['port']}'])),
        content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              SelectableText(portProgram(p), style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Text(tr('确认后不再提醒这个端口。以后如果换了别的程序，标记自动失效并重新提醒。'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              if (p['kind'] == 'database') Padding(padding: const EdgeInsets.only(top: 8), child: Text(tr('数据库不应该直接对外开放，建议改用“禁止外部访问”。'), style: TextStyle(color: cs.error))),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                  initialValue: _kind,
                  decoration: InputDecoration(labelText: tr('这个端口的流量')),
                  items: [
                    for (final (v, t) in [('qssl', 'QCC-SSL'), ('plain', tr('明文，按设计如此（例如公链节点）')), ('tls', 'TLS / HTTPS'), ('database', tr('数据库')), ('other', tr('其他，由程序自己加密'))]) DropdownMenuItem(value: v, child: Text(t))
                  ],
                  onChanged: (v) => setState(() => _kind = v!)),
              TextField(controller: _note, maxLength: 60, decoration: InputDecoration(labelText: tr('备注（可以不填）'))),
              if (_kind == 'qssl')
                TextField(
                    controller: _node,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                    decoration: InputDecoration(labelText: tr('nodeId（可以不填）'), helperText: tr('填写后，网关每次都核对对方的签名，能发现冒充'), helperMaxLines: 2)),
            ]))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('取消'))),
          FilledButton(onPressed: () => Navigator.pop(context, {'kind': _kind, 'note': _note.text.trim(), 'node': _kind == 'qssl' ? _node.text.trim() : ''}), child: Text(tr('保存'))),
        ]);
  }
}

/// 监控设置。
class WatchForm extends StatefulWidget {
  final Map<String, dynamic> data;
  final bool busy;
  final Change change;
  final VoidCallback reload;
  const WatchForm({super.key, required this.data, required this.busy, required this.change, required this.reload});
  @override
  State<WatchForm> createState() => _WatchFormState();
}

class _WatchFormState extends State<WatchForm> {
  static const _fields = ['warn', 'limit', 'recover', 'mem', 'disk', 'times', 'mbps'];
  late final Map<String, TextEditingController> _t = {for (final k in _fields) k: TextEditingController(text: '${widget.data[k]}')};
  late bool _busy = widget.data['busy'] == true, _ports = widget.data['ports'] == true;

  @override
  void dispose() {
    for (final t in _t.values) {
      t.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final a = <String, Object?>{'busy': _busy, 'ports': _ports};
    for (final k in _fields) {
      final n = int.tryParse(_t[k]!.text.trim());
      if (n == null) return toast(context, tr('请填写整数'));
      a[k] = n;
    }
    if (await widget.change('watch.set', a, tr('保存监控设置'))) widget.reload();
  }

  Widget _num(String k, String label, String unit) => SizedBox(width: 220, child: TextField(controller: _t[k], keyboardType: TextInputType.number, decoration: InputDecoration(labelText: label, suffixText: unit)));

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, d = widget.data, small = TextStyle(fontSize: 12, color: cs.onSurfaceVariant), head = Theme.of(context).textTheme.titleSmall;
    final hot = d['now'] == true, high = (d['cpuState'] as num? ?? 0) > 0 || (d['memState'] as num? ?? 0) > 0, hours = d['hours'] as num? ?? 0;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Card(
          child: ListTile(
              leading: Icon(hot ? Icons.error_outline : high ? Icons.info_outline : Icons.check_circle_outline, color: hot ? cs.error : high ? Colors.amber : Colors.greenAccent, size: 28),
              title: Text(hot ? tr('负载过高，访客暂时收到 503') : high ? tr('负载偏高') : tr('负载正常')),
              subtitle: Text('${d['error']}'.isNotEmpty ? tr('配置有错误：{0}', [serverText('${d['error']}')]) : tr('发现异常时发送邮件，并记入安全记录。没有设置邮件通报时，只记入安全记录')))),
      const SizedBox(height: 16),
      Text(tr('负载'), style: head),
      Wrap(spacing: 16, runSpacing: 4, children: [
        _num('warn', tr('CPU 高于它，持续 10 分钟提醒'), '%'),
        _num('limit', tr('CPU 高于它，持续 5 分钟算过高'), '%'),
        _num('recover', tr('低于它，持续 5 分钟算恢复'), '%'),
        _num('mem', tr('内存高于它算过高'), '%'),
        _num('disk', tr('磁盘剩余低于它提醒'), '%'),
      ]),
      SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _busy,
          onChanged: (v) => setState(() => _busy = v),
          title: Text(tr('负载过高时，让访客收到 503')),
          subtitle: Text(tr('只影响经网关访问的访客。名单里的证书和 Qcc_term 登录不受影响，恢复后自动放开'), style: small)),
      const SizedBox(height: 12),
      Text(tr('流量'), style: head),
      Wrap(spacing: 16, runSpacing: 4, children: [_num('times', tr('超过平均的多少倍提醒（0 = 不检查）'), tr('倍')), _num('mbps', tr('低于它不提醒'), 'Mbps')]),
      const SizedBox(height: 4),
      Text(hours < 25 ? tr('与最近 7 天的平均比较。已经记录 {0} 小时，满 1 天后开始判断', [hours]) : tr('与最近 7 天的平均比较'), style: small),
      const SizedBox(height: 12),
      Text(tr('程序'), style: head),
      SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _ports,
          onChanged: (v) => setState(() => _ports = v),
          title: Text(tr('出现新的端口，或有程序从临时目录运行时提醒')),
          subtitle: Text(tr('服务器被入侵时，常常先出现这两种情况。每个新程序只提醒一次'), style: small)),
      const SizedBox(height: 16),
      FilledButton(onPressed: widget.busy ? null : _save, child: Text(tr('保存'))),
      const SizedBox(height: 16),
      Text(tr('监控是为了尽早发现问题，不能阻止已经拿到 root 权限的攻击者。'), style: small),
    ]);
  }
}
