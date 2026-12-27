import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../i18n/i18n.dart';
import '../model/session.dart';
import '../net/client.dart';
import '../net/qssl.dart';
import 'dialogs.dart';

/// 远程目录：单击选中，双击进入，右键操作。
class FilesPanel extends StatefulWidget {
  final VpsSession session;
  final String user;
  const FilesPanel({super.key, required this.session, required this.user});
  @override
  State<FilesPanel> createState() => _FilesPanelState();
}

class _FilesPanelState extends State<FilesPanel> {
  late String _dir = widget.user == 'root' ? '/root' : '/home/${widget.user}';
  late final _path = TextEditingController(text: _dir);
  List<RemoteFile> _files = const [];
  final Set<String> _sel = {};
  String? _err;
  bool _loading = false, _wasOnline = false, _hidden = false;
  int _req = 0;

  VpsSession get _s => widget.session;
  String _join(String n) => _dir == '/' ? '/$n' : '$_dir/$n';

  @override
  void initState() {
    super.initState();
    _s.addListener(_changed);
    _changed();
  }

  @override
  void dispose() {
    _s.removeListener(_changed);
    _path.dispose();
    super.dispose();
  }

  void _changed() {
    if (_s.online && !_wasOnline) _load(_dir);
    _wasOnline = _s.online;
  }

  Future<void> _load(String dir) async {
    final c = _s.fileConn, q = ++_req;
    if (c == null) return;
    if (mounted) setState(() => _loading = true);
    try {
      final (real, list) = await RemoteFiles(c, widget.user).list(dir);
      if (!mounted || q != _req) return;
      setState(() {
        _dir = real;
        _path.text = real;
        _files = list;
        _sel.clear();
        _err = null;
        _loading = false;
      });
    } on GwError catch (e) {
      if (mounted && q == _req) {
        setState(() {
          _err = e.message;
          _loading = false;
        });
      }
    }
  }

  Future<void> _do(Future<void> Function(RemoteFiles f) job) async {
    final c = _s.fileConn;
    if (c == null) return;
    try {
      await job(RemoteFiles(c, widget.user));
    } on GwError catch (e) {
      if (mounted) toast(context, e.message);
    }
    if (mounted) await _load(_dir);
  }

  // ── 上传 ──

  Future<void> _uploadFiles() async {
    final fs = [for (final x in await openFiles()) File(x.path)];
    if (fs.isNotEmpty) await _upload(fs);
  }

  Future<void> _uploadDir() async {
    final d = await getDirectoryPath();
    if (d != null) await _upload([Directory(d)]);
  }

  Future<void> _upload(List<FileSystemEntity> items) async {
    final dir = _dir;
    String base(FileSystemEntity e) => e.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    final names = {for (final f in _files) f.name}, clash = [for (final e in items) if (names.contains(base(e))) base(e)];
    if (clash.isNotEmpty && !await confirm(context, tr('覆盖同名文件？'), tr('{0}\n\n目录会合并，其中的同名文件会被覆盖。', [clash.join('\n')]), action: tr('覆盖'))) return;
    for (final e in items) {
      final remote = dir == '/' ? '/${base(e)}' : '$dir/${base(e)}';
      if (e is File) {
        await _s.run('↑ ${base(e)}', await e.length(), (t, r) => r.upload(e, remote, overwrite: clash.contains(base(e)), on: t.add, cancelled: () => t.cancelled), widget.user);
      } else if (e is Directory) {
        // 不跟随符号链接
        final all = [await for (final x in e.list(recursive: true, followLinks: false)) if (x is File || x is Directory) x];
        var total = 0;
        for (final x in all.whereType<File>()) {
          total += await x.length();
        }
        await _s.run('↑ ${base(e)}/', total, (t, r) async {
          Future<void> mk(String p) async {
            try {
              await r.mkdir(p);
            } on GwError {
              if ((await r.list(p)).$1.isEmpty) rethrow; // 已经存在的目录可以列出；否则是真的失败
            }
          }

          await mk(remote);
          final root = e.absolute.path.replaceAll(RegExp(r'[/\\]+$'), '');
          for (final x in all) {
            if (t.cancelled) throw GwError(GwError.io, tr('已取消'));
            final rel = x.absolute.path.substring(root.length).replaceAll(Platform.pathSeparator, '/');
            if (x is Directory) {
              await mk('$remote$rel');
            } else if (x is File) {
              await r.upload(x, '$remote$rel', overwrite: true, on: t.add, cancelled: () => t.cancelled);
            }
          }
        }, widget.user);
      }
    }
    if (mounted) await _load(_dir);
  }

  // ── 下载 ──

  Future<void> _download(List<RemoteFile> items) async {
    final dir = _dir, to = await getDirectoryPath(confirmButtonText: tr('下载到这里'));
    if (to == null || !mounted) return;
    final clash = [for (final f in items) if (FileSystemEntity.typeSync('$to/${f.localName}') != FileSystemEntityType.notFound) f.localName];
    if (clash.isNotEmpty && !await confirm(context, tr('覆盖本机同名文件？'), tr('{0}\n\n目录会合并，其中的同名文件会被覆盖。', [clash.join('\n')]), action: tr('覆盖'))) return;
    for (final f in items) {
      final remote = dir == '/' ? '/${f.name}' : '$dir/${f.name}';
      if (!f.isDir) {
        await _s.run('↓ ${f.name}', f.size, (t, r) => r.download(remote, File('$to/${f.localName}'), on: t.add, cancelled: () => t.cancelled), widget.user);
      } else {
        await _s.run('↓ ${f.name}/', 0, (t, r) => _fetchDir(t, r, remote, '$to/${f.localName}', 0), widget.user);
      }
    }
  }

  Future<void> _fetchDir(Transfer t, RemoteFiles r, String remote, String local, int depth) async {
    if (depth > 64) throw GwError(GwError.io, tr('目录层级过深'));
    await Directory(local).create(recursive: true);
    final (_, list) = await r.list(remote);
    t.total += list.where((f) => f.type == 'f').fold(0, (n, f) => n + f.size);
    for (final f in list) {
      if (t.cancelled) throw GwError(GwError.io, tr('已取消'));
      if (f.isDir) {
        await _fetchDir(t, r, '$remote/${f.name}', '$local/${f.localName}', depth + 1);
      } else if (f.type == 'f') {
        await r.download('$remote/${f.name}', File('$local/${f.localName}'), on: t.add, cancelled: () => t.cancelled); // 符号链接与设备文件跳过
      }
    }
  }

  // ── 其他 ──

  Future<void> _mkdir() async {
    final n = await askText(context, tr('新建目录'), label: tr('目录名'));
    if (n != null) await _do((f) => f.mkdir(_join(n)));
  }

  Future<void> _rename(RemoteFile f) async {
    final n = await askText(context, tr('改名'), initial: f.name, label: tr('新名称'));
    if (n != null && n != f.name) await _do((r) => r.rename(_join(f.name), _join(n)));
  }

  Future<void> _delete(List<RemoteFile> items) async {
    final dirs = items.any((f) => f.isDir);
    if (!await confirm(context, tr('从服务器删除 {0} 项？', [items.length]), tr('{0}{1}\n\n{2}删除后无法恢复。', [items.take(20).map((f) => _join(f.name)).join('\n'), items.length > 20 ? '\n…' : '', dirs ? tr('目录会连同里面的全部内容一起删除。') : '']),
        action: tr('删除'), danger: true)) {
      return;
    }
    await _do((r) async {
      for (final f in items) {
        await r.delete(_join(f.name), recursive: f.isDir);
      }
    });
  }

  Future<void> _menu(TapDownDetails d, RemoteFile f) async {
    if (!_sel.contains(f.name)) setState(() => _sel..clear()..add(f.name));
    final items = [for (final x in _files) if (_sel.contains(x.name)) x];
    final box = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final a = await showMenu<String>(context: context, position: RelativeRect.fromRect(d.globalPosition & Size.zero, Offset.zero & box.size), items: [
      if (items.length == 1 && f.opensAsDir) PopupMenuItem(value: 'open', child: Text(tr('打开'))),
      PopupMenuItem(value: 'get', child: Text(tr('下载…'))),
      if (items.length == 1) PopupMenuItem(value: 'ren', child: Text(tr('改名…'))),
      const PopupMenuDivider(),
      PopupMenuItem(value: 'del', child: Text(tr('删除…'))),
    ]);
    if (!mounted) return;
    switch (a) {
      case 'open':
        await _load(_join(f.name));
      case 'get':
        await _download(items);
      case 'ren':
        await _rename(f);
      case 'del':
        await _delete(items);
    }
  }

  DateTime _lastTap = DateTime(0);
  String _lastName = '';

  void _tap(RemoteFile f) {
    final now = DateTime.now(), twice = _lastName == f.name && now.difference(_lastTap).inMilliseconds < 400;
    _lastTap = now;
    _lastName = f.name;
    if (twice && f.opensAsDir) {
      _load(_join(f.name));
      return;
    }
    final h = HardwareKeyboard.instance, k = h.isMetaPressed || h.isControlPressed || h.isShiftPressed; // 按住 ⌘ / Ctrl 多选
    setState(() {
      if (!k) _sel.clear();
      if (!_sel.remove(f.name)) _sel.add(f.name);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, on = _s.online;
    final shown = [for (final f in _files) if (_hidden || !f.name.startsWith('.')) f];
    Widget btn(IconData i, String tip, VoidCallback f) => IconButton(icon: Icon(i, size: 18), tooltip: tip, onPressed: on ? f : null);
    return Column(children: [
      Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
          child: TextField(controller: _path, enabled: on, style: const TextStyle(fontSize: 13), decoration: const InputDecoration(isDense: true, border: OutlineInputBorder()), onSubmitted: (v) => _load(v.trim()))),
      Row(children: [
        btn(Icons.arrow_upward, tr('上一级'), () {
          final i = _dir.lastIndexOf('/');
          _load(i <= 0 ? '/' : _dir.substring(0, i));
        }),
        btn(Icons.refresh, tr('刷新'), () => _load(_dir)),
        btn(Icons.create_new_folder_outlined, tr('新建目录'), _mkdir),
        btn(Icons.upload_file, tr('上传文件'), _uploadFiles),
        btn(Icons.drive_folder_upload, tr('上传目录'), _uploadDir),
        const Spacer(),
        btn(_hidden ? Icons.visibility : Icons.visibility_off, _hidden ? tr('隐藏以 . 开头的文件') : tr('显示以 . 开头的文件'), () => setState(() => _hidden = !_hidden)),
      ]),
      SizedBox(height: 2, child: _loading ? const LinearProgressIndicator() : null),
      if (_err != null) Padding(padding: const EdgeInsets.all(8), child: Text(_err!, style: TextStyle(color: cs.error, fontSize: 12))),
      Expanded(
          child: ListView.builder(
              itemCount: shown.length,
              itemExtent: 26,
              itemBuilder: (_, i) {
                final f = shown[i];
                return Tooltip(
                    waitDuration: const Duration(milliseconds: 800),
                    message: '${f.modeText}  ${f.owner}:${f.group}  ${sizeText(f.size)}\n${f.modified}${f.linkTo == null ? '' : '\n→ ${f.linkTo}'}',
                    child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: on ? () => _tap(f) : null,
                        onSecondaryTapDown: on ? (d) => _menu(d, f) : null,
                        child: Container(
                            color: _sel.contains(f.name) ? cs.primaryContainer : null,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Row(children: [
                              Icon(f.opensAsDir ? Icons.folder : f.type == 'l' ? Icons.link : Icons.insert_drive_file_outlined, size: 16, color: f.opensAsDir ? cs.primary : cs.onSurfaceVariant),
                              const SizedBox(width: 6),
                              Expanded(child: Text(f.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
                              if (f.type == 'f') Text(sizeText(f.size), style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                            ]))));
              })),
      if (_s.transfers.isNotEmpty)
        Container(
            constraints: const BoxConstraints(maxHeight: 160),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: cs.outlineVariant))),
            child: ListView(shrinkWrap: true, children: [
              for (final t in _s.transfers)
                Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    child: Row(children: [
                      Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(t.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                        Text(t.status, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: t.ok == false ? cs.error : cs.onSurfaceVariant)),
                        if (t.ok == null) LinearProgressIndicator(value: t.total > 0 ? (t.done / t.total).clamp(0, 1).toDouble() : null),
                      ])),
                      if (t.ok == null) IconButton(icon: const Icon(Icons.close, size: 16), tooltip: tr('取消'), onPressed: () => t.cancelled = true),
                    ])),
            ])),
    ]);
  }
}
