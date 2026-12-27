import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';

import '../i18n/text.dart';
import '../net/client.dart';
import '../net/conn.dart';
import '../net/qssl.dart';
import 'store.dart';

enum LinkState { offline, connecting, online, reconnecting }

/// 一台 VPS 的会话：两条加密连接（终端 / 文件），一次密码。断线后 10 分钟内自动恢复，不需要私钥。
class VpsSession extends ChangeNotifier {
  final Vps vps;
  final AppStore store;
  VpsSession(this.vps, this.store);

  LinkState state = LinkState.offline;
  String message = '';
  List<String> users = const [];
  DateTime? expiresAt;
  final List<ShellTab> tabs = [];
  final List<Transfer> transfers = [];

  GwSession? _shell, _file;
  int _gen = 0; // 每次登录 / 断开加一：旧的重连循环据此停止

  bool get online => state == LinkState.online;
  GwConn? get fileConn => _file?.conn;

  void _set(LinkState s, [String m = '']) {
    state = s;
    message = m;
    notifyListeners();
  }

  /// 登录。失败抛 [GwError]。
  Future<void> connect(GwIdentity me, int ttlMinutes) async {
    disconnect();
    final g = _gen;
    _set(LinkState.connecting);
    GwSession? a, b;
    try {
      final dev = Platform.localHostname, relay = _relay();
      a = await GwSession.login(vps.host, vps.port, vps.admin, me, ttlMinutes: ttlMinutes, device: dev, relay: relay);
      b = await GwSession.login(vps.host, vps.port, vps.admin, me, ttlMinutes: ttlMinutes, device: dev, relay: relay);
    } on GwError catch (e) {
      a?.conn.close();
      if (g == _gen) _set(LinkState.offline, e.code == GwError.notAuthorised ? tr('没有权限：服务器上没有这张证书的公钥（qccgw add）') + e.warning : e.message);
      rethrow;
    }
    if (g != _gen) {
      a.conn.close();
      b.conn.close();
      throw GwError(0, tr('已取消'));
    }
    _shell = a;
    _file = b;
    users = a.users;
    expiresAt = a.expiresAt;
    _watch(a, g, (s) => _shell = s, _reattach);
    _watch(b, g, (s) => _file = s, null);
    _set(LinkState.online);
    if (tabs.any((t) => !t.ended)) {
      await _reattach();
    } else {
      await openShell();
    }
  }

  Relay? _relay() {
    try {
      return store.relayOf(vps);
    } on FormatException catch (e) {
      throw GwError(14, e.message);
    }
  }

  void disconnect() {
    _gen++;
    _shell?.conn.close();
    _file?.conn.close();
    _shell = _file = null;
    if (state != LinkState.offline) _set(LinkState.offline, tr('已断开'));
  }

  void _watch(GwSession s, int g, void Function(GwSession) set, Future<void> Function()? after) {
    s.conn.done.then((why) async {
      if (g != _gen || why == null) return;
      for (final t in tabs) {
        t._revive();
        // 两条连接谁先收到停止通知不一定，所以在这里统一通知所有标签
        if (why.code == GwError.stopping && !t.ended && t._id != null) t._lost(why.message);
      }
      if (why.code != 0 || !s.canResume) return _end(g, why.code == 0 ? tr('会话到期，请重新登录') : why.message);
      _set(LinkState.reconnecting, why.message);
      final t = Stopwatch()..start();
      for (var wait = 1; t.elapsed.inSeconds < 590; wait = wait < 10 ? wait * 2 : 15) {
        await Future<void>.delayed(Duration(seconds: wait));
        if (g != _gen) return;
        try {
          final n = await s.resume(vps.host, vps.port, _relay()); // 断线期间改过地址就连新的
          if (g != _gen) return n.conn.close();
          set(n);
          _watch(n, g, set, after);
          if (!(_shell!.conn.isClosed) && !(_file!.conn.isClosed)) _set(LinkState.online);
          await after?.call();
          return;
        } on GwError catch (e) {
          if (e.code != 0) return _end(g, e.code == GwError.resumeInvalid ? tr('断开时间过长，请重新登录') : e.message);
          message = e.message;
          notifyListeners();
        }
      }
      _end(g, tr('网络中断超过 10 分钟，请重新登录'));
    });
  }

  void _end(int g, String why) {
    if (g != _gen) return;
    disconnect();
    _set(LinkState.offline, why);
  }

  /// 断开并重新建立文件连接。返回是否在 [limit] 内恢复 —— 证明服务器现在仍然能连上。
  Future<bool> verifyReconnect([Duration limit = const Duration(seconds: 30)]) async {
    final old = _file;
    if (old == null || !online) return false;
    old.conn.drop();
    final t = Stopwatch()..start();
    while (t.elapsed < limit) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (!identical(_file, old) && online && _file != null) return true;
      if (state == LinkState.offline) return false;
    }
    return false;
  }

  // ── 终端 ──

  Future<void> openShell([String? user]) async {
    final c = _shell?.conn;
    if (c == null) return;
    final t = ShellTab(this, user ?? users.first);
    tabs.add(t);
    notifyListeners();
    await t._open(c);
  }

  Future<void> _reattach() async {
    final c = _shell?.conn;
    if (c == null) return;
    for (final t in tabs.toList()) {
      if (!t.ended) await t._open(c);
    }
  }

  void closeShell(ShellTab t) {
    tabs.remove(t);
    t._stream?.eof(); // 网关收到后结束这个 shell
    t.ended = true;
    notifyListeners();
  }

  // ── 传输 ──

  Future<void> run(String name, int total, Future<void> Function(Transfer t, RemoteFiles f) job, String user) async {
    final c = _file?.conn;
    if (c == null) throw GwError(0, tr('没有连接'));
    final t = Transfer._(name, total, this);
    transfers.insert(0, t);
    if (transfers.length > 50) transfers.removeRange(50, transfers.length);
    notifyListeners();
    try {
      await job(t, RemoteFiles(c, user));
      t.status = tr('完成');
      t.ok = true;
    } catch (e) {
      t.status = e is FileSystemException ? tr('本机文件错误：{0}（{1}）', [e.message, e.path ?? '']) : '$e';
      t.ok = false;
    }
    notifyListeners();
  }

  void _tick() => notifyListeners();
}

/// 一个传输任务（一个文件或一个目录）。
class Transfer {
  final String name;
  int total;
  final VpsSession _s;
  int done = 0;
  bool cancelled = false;
  bool? ok; // null = 进行中
  String status = '';
  final Stopwatch _w = Stopwatch()..start();
  int _shown = 0;
  Transfer._(this.name, this.total, this._s);

  void add(int n) {
    done += n;
    final ms = _w.elapsedMilliseconds;
    if (ms - _shown < 200) return;
    _shown = ms;
    status = '${sizeText(done)} / ${sizeText(total)}  ${(done / 1048.576 / ms).toStringAsFixed(1)} MB/s';
    _s._tick();
  }
}

String sizeText(int n) => n < 1024 ? '$n B' : n < 1 << 20 ? '${(n / 1024).toStringAsFixed(1)} KB' : n < 1 << 30 ? '${(n / 1048576).toStringAsFixed(1)} MB' : '${(n / 1073741824).toStringAsFixed(2)} GB';

/// 一个终端标签。断线期间画面保留；接回后只补发缺的输出。
class ShellTab {
  final VpsSession session;
  final String user;
  final Terminal terminal = Terminal(maxLines: 10000);
  final TerminalController controller = TerminalController();
  GwStream? _stream;
  String? _id;
  int _have = 0, _cols = 80, _rows = 24;
  bool ended = false;
  DateTime? _exitAt;
  late ByteConversionSink _utf8 = _decoder();
  Future<void> _sending = Future.value();

  ShellTab(this.session, this.user) {
    terminal.onOutput = (s) {
      final st = _stream;
      if (st == null || ended) return;
      final b = Uint8List.fromList(utf8.encode(s));
      _sending = _sending.then((_) => st.write(b)).catchError((_) {}); // 严格按输入顺序发送
    };
    terminal.onResize = (w, h, pw, ph) {
      _cols = w.clamp(1, 1000);
      _rows = h.clamp(1, 1000);
      _stream?.sendCtrl({'cols': _cols, 'rows': _rows});
    };
  }

  ByteConversionSink _decoder() => const Utf8Decoder(allowMalformed: true).startChunkedConversion(StringConversionSink.fromStringSink(_TermSink(terminal)));

  Future<void> _open(GwConn c) async {
    try {
      final id = _id;
      final s = await c.open(
          id == null
              ? {'kind': 'shell', 'user': user, 'cols': _cols, 'rows': _rows, 'term': 'xterm-256color'}
              : {'kind': 'shell', 'user': user, 'attach': id, 'have': _have},
          interactive: true);
      _stream = s;
      _id = '${s.openedInfo['shellId']}';
      final from = (s.openedInfo['from'] as num?)?.toInt() ?? 0;
      if (from != _have) {
        // 断线期间输出太多，中间有缺失：清屏后从网关保留的最早处重放
        _utf8 = _decoder();
        terminal.write('\x1b[0m\x1b[2J\x1b[3J\x1b[H');
        _have = from;
      }
      s.sendCtrl({'cols': _cols, 'rows': _rows});
      unawaited(_pump(s));
    } on GwError catch (e) {
      if (e.code == GwError.unavailable && _id != null) {
        // 接回时原来的 shell 已经不在（服务器重启过，或断开超过 10 分钟）：在同一个标签里打开新的
        _lost(tr('原来的终端已结束，以下是新终端'));
        return _open(c);
      }
      if (e.code != 0) _finish(e.message);
    }
  }

  Future<void> _pump(GwStream s) async {
    try {
      for (Uint8List? d; (d = await s.read()) != null;) {
        _have += d!.length;
        _utf8.add(d);
      }
      final c = await s.ctrl();
      s.eof();
      _exitAt = DateTime.now();
      _finish(tr('已退出（{0}）', [c?['exit'] ?? '?']));
    } on GwError catch (e) {
      // 连接断开（0）或会话到期（8）：终端仍在网关上保留 10 分钟，等待接回
      if (!identical(_stream, s) || e.code == 0 || e.code == GwError.sessionExpired) return;
      e.code == GwError.stopping ? _lost(e.message) : _finish(e.message);
    }
  }

  /// shell 已经没有了，但标签保留：下次登录时在这里打开新的 shell。
  void _lost(String m) {
    _id = null;
    _stream = null;
    _have = 0;
    _utf8 = _decoder();
    terminal.write('\x1b[?1049l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?2004l\x1b[?25h\x1b[0m\r\n\x1b[33m[$m]\x1b[0m\r\n'); // 退出全屏程序留下的模式
    session._tick();
  }

  /// 服务器关机时，系统可能先结束 shell、再断开连接。退出后 15 秒内连接就断了，视为关机造成的：保留标签，下次登录打开新终端。
  void _revive() {
    final at = _exitAt;
    if (!ended || at == null || DateTime.now().difference(at).inSeconds > 15) return;
    _exitAt = null;
    ended = false;
    _lost(tr('服务器已断开，重新登录后在这里打开新终端'));
  }

  void _finish(String m) {
    if (ended) return;
    ended = true;
    terminal.write('\r\n\x1b[33m[$m]\x1b[0m\r\n');
    session._tick();
  }
}

class _TermSink implements StringSink {
  final Terminal t;
  _TermSink(this.t);
  @override
  void write(Object? o) => t.write('$o');
  @override
  void writeAll(Iterable<dynamic> o, [String sep = '']) => t.write(o.join(sep));
  @override
  void writeCharCode(int c) => t.write(String.fromCharCode(c));
  @override
  void writeln([Object? o = '']) => t.write('$o\n');
}
