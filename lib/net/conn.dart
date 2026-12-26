import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:liboqs/liboqs.dart' as oqs;

import 'qssl.dart';

/// 签名身份。私钥由调用方持有，签完后调用方负责擦除。
class GwIdentity {
  final String address;
  final Uint8List publicKey;
  final FutureOr<Uint8List> Function(Uint8List message) sign;
  GwIdentity(this.address, this.publicKey, this.sign);
}

Uint8List _json(Map<String, Object?> m) => Uint8List.fromList(utf8.encode(jsonEncode(m)));
Map<String, dynamic> _parse(Uint8List b) {
  try {
    return jsonDecode(utf8.decode(b)) as Map<String, dynamic>;
  } catch (_) {
    throw QsslProtocolError('JSON 格式错误');
  }
}

GwError _errorOf(Map<String, dynamic> m) =>
    GwError((m['error'] as num?)?.toInt() ?? 14, '${m['message'] ?? m['name'] ?? '网关拒绝'}', (m['retryAfter'] as num?)?.toInt() ?? 0);

/// 连接上的一条流。
class GwStream {
  final GwConn _c;
  final int id;
  final bool interactive;
  final Queue<Uint8List> _q = Queue();
  final Queue<Map<String, dynamic>> _ctrls = Queue();
  final Completer<Map<String, dynamic>> _opened = Completer();
  Completer<void>? _wake, _credit;
  int _window = Qssl.initialWindow, _recvLeft = Qssl.initialWindow, _consumed = 0, _sendLeft = Qssl.initialWindow;
  bool _eofIn = false, _eofOut = false;
  GwError? _err;

  /// OPENED 携带的信息
  Map<String, dynamic> openedInfo = const {};

  GwStream._(this._c, this.id, this.interactive) {
    _opened.future.ignore();
  }

  void _notify() {
    final w = _wake;
    _wake = null;
    w?.complete();
  }

  void _notifyCredit() {
    final w = _credit;
    _credit = null;
    w?.complete();
  }

  /// 下一块数据；null = 对方已发完。
  Future<Uint8List?> read() async {
    while (_q.isEmpty) {
      if (_err != null) throw _err!;
      if (_eofIn) return null;
      await (_wake ??= Completer<void>()).future;
    }
    final b = _q.removeFirst();
    _consumed += b.length;
    if (_consumed >= _window ~/ 4 && !_eofIn && _err == null) {
      var give = _consumed;
      _consumed = 0;
      // 队列已读空 = 瓶颈在线路：放大窗口。开着终端的连接不放大，避免按键变慢
      if (_q.isEmpty && _window < Qssl.maxWindow && !_c.hasInteractive) {
        give += _window;
        _window *= 2;
      }
      _recvLeft += give;
      _c._send(Qssl.window, id, Uint8List(4)..buffer.asByteData().setUint32(0, give));
    }
    return b;
  }

  /// 下一个 CTRL；对方结束时返回 null。
  Future<Map<String, dynamic>?> ctrl() async {
    while (_ctrls.isEmpty) {
      if (_err != null) throw _err!;
      if (_eofIn) return null;
      await (_wake ??= Completer<void>()).future;
    }
    return _ctrls.removeFirst();
  }

  Future<void> write(Uint8List b) async {
    var off = 0;
    while (off < b.length) {
      while (_sendLeft <= 0 && _err == null) {
        await (_credit ??= Completer<void>()).future;
      }
      if (_err != null) throw _err!;
      if (_eofOut) throw StateError('本方向已结束');
      var n = b.length - off;
      if (n > 16384) n = 16384;
      if (n > _sendLeft) n = _sendLeft;
      _sendLeft -= n;
      _c._send(Qssl.data, id, Uint8List.sublistView(b, off, off + n), pad: interactive ? Qssl.shellPad(n) : 0);
      off += n;
    }
  }

  void sendCtrl(Map<String, Object?> m) {
    if (_err == null) _c._send(Qssl.ctrl, id, _json(m));
  }

  void eof() {
    if (_eofOut || _err != null) return;
    _eofOut = true;
    _c._send(Qssl.eof, id, Uint8List(0));
    _done();
  }

  void reset([int code = GwError.io, String message = '已取消']) {
    if (_err != null) return;
    _fail(GwError(code, message));
    _c._send(Qssl.reset, id, _json({'error': code, 'message': message}));
  }

  void _fail(GwError e) {
    if (_err != null) return;
    _err = e;
    _q.clear();
    if (!_opened.isCompleted) _opened.completeError(e);
    _c._streams.remove(id);
    _notify();
    _notifyCredit();
  }

  void _done() {
    if (_eofIn && _eofOut) _c._streams.remove(id);
  }
}

/// 握手完成后的一条加密连接。
class GwConn {
  final _Wire _w;
  final QsslDirection _tx, _rx;
  final Map<int, GwStream> _streams = {};
  int _next = 1;
  GwError? _why;
  bool _closed = false;
  Timer? _beat;
  final Stopwatch _clock = Stopwatch()..start();
  int _lastRx = 0, _lastTx = 0;
  final Completer<GwError?> _done = Completer();

  GwConn._(this._w, this._tx, this._rx);

  bool get isClosed => _closed;

  /// 连接结束时完成。GwError.code：8 会话到期、16 授权撤销 …… 来自网关；0 = 网络中断（可以恢复）；null = 本端主动关闭。
  Future<GwError?> get done => _done.future;

  bool get hasInteractive => _streams.values.any((s) => s.interactive);

  void _start() {
    _beat = Timer.periodic(const Duration(seconds: 5), (_) {
      final now = _clock.elapsedMilliseconds;
      if (now - _lastRx > 60000) {
        _close(GwError(0, '网络中断（60 秒没有收到数据）'));
      } else if (now - (_lastTx < _lastRx ? _lastTx : _lastRx) > 20000) {
        _send(Qssl.ping, 0, Uint8List(8));
      }
    });
    _w.listen(_onOuter, (e) => _close(e));
  }

  void _send(int type, int stream, Uint8List p, {int pad = 0}) {
    if (_closed) return;
    if (_tx.needRekey) _w.add(_tx.seal(Qssl.rekey, 0, Uint8List(0)));
    _w.add(_tx.seal(type, stream, p, pad: pad));
    _lastTx = _clock.elapsedMilliseconds;
  }

  Future<GwStream> open(Map<String, Object?> req, {bool interactive = false}) async {
    if (_closed) throw _why ?? GwError(0, '连接已断开');
    final s = GwStream._(this, _next, interactive);
    _next += 2;
    _streams[s.id] = s;
    _send(Qssl.open, s.id, _json({...req}..removeWhere((k, v) => v == null)));
    s.openedInfo = await s._opened.future.timeout(const Duration(seconds: 20), onTimeout: () {
      s.reset(15, '对方没有响应');
      throw GwError(0, '对方没有响应');
    });
    return s;
  }

  void _onOuter(int type, Uint8List body) {
    if (_closed) return;
    try {
      if (type != Qssl.record) throw QsslProtocolError('握手后收到类型 $type 的外层帧');
      final f = _rx.open(body);
      _lastRx = _clock.elapsedMilliseconds;
      _handle(f);
    } on GwError catch (e) {
      _close(e);
    }
  }

  void _handle(QsslFrame f) {
    switch (f.type) {
      case Qssl.ping:
        _send(Qssl.pong, 0, f.payload);
      case Qssl.pong || Qssl.rekey:
        break;
      case Qssl.goaway:
        _close(_errorOf(_parse(f.payload)));
      case Qssl.opened || Qssl.reset || Qssl.data || Qssl.eof || Qssl.window || Qssl.ctrl:
        final s = _streams[f.stream];
        if (s == null) {
          if (f.stream.isEven || f.stream >= _next) throw QsslProtocolError('流 ${f.stream} 不存在');
          return; // 刚结束的流上还在途的帧
        }
        switch (f.type) {
          case Qssl.data:
            if (s._eofIn) throw QsslProtocolError('EOF 之后又收到 DATA');
            s._recvLeft -= f.payload.length;
            if (s._recvLeft < 0) throw QsslProtocolError('超出接收窗口');
            if (f.payload.isNotEmpty) s._q.add(f.payload);
            s._notify();
          case Qssl.eof:
            s._eofIn = true;
            s._notify();
            s._done();
          case Qssl.window:
            if (f.payload.length != 4) throw QsslProtocolError('WINDOW 长度错误');
            final n = ByteData.sublistView(f.payload).getUint32(0);
            s._sendLeft += n;
            if (n == 0 || s._sendLeft > Qssl.maxWindow) throw QsslProtocolError('WINDOW 数值错误');
            s._notifyCredit();
          case Qssl.ctrl:
            if (s._ctrls.length >= 64) throw QsslProtocolError('CTRL 过多');
            s._ctrls.add(_parse(f.payload));
            s._notify();
          case Qssl.opened:
            final m = _parse(f.payload);
            if (!s._opened.isCompleted) s._opened.complete(m);
          default:
            s._fail(_errorOf(_parse(f.payload)));
        }
      default:
        throw QsslProtocolError('未知的内层帧类型 ${f.type}');
    }
  }

  void close() => _close(null);

  /// 模拟断线，让上层自动恢复（验证服务器确实能重新连上）。
  void drop() => _close(GwError(0, '正在重新连接'));

  void _close(GwError? why) {
    if (_closed) return;
    _closed = true;
    _why = why;
    _beat?.cancel();
    _w.close();
    for (final s in _streams.values.toList()) {
      s._fail(why ?? GwError(0, '连接已关闭'));
    }
    _streams.clear();
    _tx.erase();
    _rx.erase();
    _done.complete(why);
  }
}

/// TCP 上的外层帧收发。
class _Wire {
  final Socket _s;
  final Queue<(int, Uint8List)> _q = Queue();
  Completer<(int, Uint8List)>? _want;
  void Function(int, Uint8List)? _on;
  void Function(GwError)? _onEnd;
  Uint8List _buf = Uint8List(256 * 1024);
  int _r = 0, _n = 0;
  GwError? _end;

  _Wire(this._s) {
    _s.setOption(SocketOption.tcpNoDelay, true);
    _s.listen(_feed, onError: (Object e) => _finish('网络中断'), onDone: () => _finish('连接被关闭'), cancelOnError: true);
    _s.done.then((_) {}, onError: (Object e) => _finish('网络中断'));
  }

  static Future<_Wire> dial(String host, int port) async {
    try {
      return _Wire(await Socket.connect(host, port, timeout: const Duration(seconds: 10)));
    } on SocketException catch (e) {
      throw GwError(0, '连不上服务器（${e.osError?.message ?? e.message}）');
    }
  }

  void _feed(Uint8List d) {
    if (_n + d.length > _buf.length) {
      final need = _n - _r + d.length;
      final b = need > _buf.length ? Uint8List(need * 2) : _buf;
      b.setRange(0, _n - _r, _buf, _r);
      _buf = b;
      _n -= _r;
      _r = 0;
    }
    _buf.setRange(_n, _n + d.length, d);
    _n += d.length;
    while (_end == null && _n - _r >= 5) {
      final len = ByteData.sublistView(_buf).getUint32(_r);
      if (len < 1 || len > Qssl.maxOuter) return _fail(QsslProtocolError('外层帧长度超出范围'));
      if (_n - _r < 4 + len) break;
      final type = _buf[_r + 4], body = Uint8List.fromList(Uint8List.sublistView(_buf, _r + 5, _r + 4 + len));
      _r += 4 + len;
      final on = _on;
      if (on != null) {
        on(type, body);
      } else if (_want != null) {
        final w = _want!;
        _want = null;
        w.complete((type, body));
      } else {
        if (_q.length > 8) return _fail(QsslProtocolError('握手期间收到过多数据'));
        _q.add((type, body));
      }
    }
    if (_r == _n) _r = _n = 0;
  }

  void _finish(String m) => _fail(GwError(0, m));

  void _fail(GwError e) {
    if (_end != null) return;
    _end = e;
    _s.destroy();
    final w = _want;
    _want = null;
    w?.completeError(e);
    _onEnd?.call(e);
  }

  Future<(int, Uint8List)> next() {
    if (_q.isNotEmpty) return Future.value(_q.removeFirst());
    if (_end != null) return Future.error(_end!);
    return (_want = Completer()).future;
  }

  void listen(void Function(int, Uint8List) on, void Function(GwError) onEnd) {
    _on = on;
    _onEnd = onEnd;
    while (_q.isNotEmpty) {
      final x = _q.removeFirst();
      on(x.$1, x.$2);
    }
    if (_end != null) onEnd(_end!);
  }

  void add(Uint8List b) {
    if (_end == null) _s.add(b);
  }

  void close() {
    if (_end != null) return;
    _end = GwError(0, '连接已关闭');
    _s.flush().then((_) => _s.destroy(), onError: (_) => _s.destroy());
  }
}

/// 一次登录的结果；恢复凭证只在内存。
class GwSession {
  final GwConn conn;
  final Map<String, dynamic> info;
  final String host, id;
  final int port;
  final Uint8List? _rid;
  final Uint8List _secret, _th;

  GwSession._(this.conn, this.info, this.host, this.port, this.id, this._secret, this._th)
      : _rid = info['rid'] is String ? unb64u(info['rid'] as String) : null;

  bool get canResume => _rid != null && DateTime.now().isBefore(expiresAt);
  DateTime get expiresAt => DateTime.fromMillisecondsSinceEpoch((info['expiresAt'] as num).toInt());
  List<String> get users => [for (final u in (info['users'] as List? ?? const [])) '$u'];

  /// 完整登录。[me] = null 为匿名；[ttlMinutes] = 会话时长，0 = 服务器上限。
  static Future<GwSession> login(String host, int port, String id, GwIdentity? me, {int ttlMinutes = 0, String device = ''}) =>
      _guard(host, port, (w) async {
        w.add(Qssl.preface);
        final kem = _Kem();
        try {
          final cr = randomBytes(32);
          w.add(Qssl.outer(Qssl.clientHello, _json({'v': Qssl.magic, 'suite': Qssl.suite, 'cr': b64u(cr), 'id': id, 'idType': 'node', 'ek': b64u(kem.ek)})));
          final j = _parse(await _expect(w, Qssl.serverHello));
          final sr = _b(j, 'sr', 32), sid = _b(j, 'sid', 16), ct = _b(j, 'ct', 1568), pk = _b(j, 'pk', 2592), sig = _b(j, 'sig', 4627);
          if (j['addr'] != id || qccAddressOf(pk) != id) throw GwError(3, '对方不是这台服务器（身份不符）');
          final th = Qssl.transcript(cr: cr, id: id, ek: kem.ek, sr: sr, sid: sid, ct: ct, addr: id, pk: pk, isPublic: j['public'] == true, ref: '${j['ref'] ?? ''}');
          if (!_verify(pk, Qssl.sigInput(th), sig)) throw GwError(3, '服务器签名验证失败');
          final ss = kem.decapsulate(ct), s = QsslSecrets(ss, th);
          ss.fillRange(0, ss.length, 0);
          final Map<String, Object?> auth = me == null
              ? {'anonymous': true}
              : {
                  'addr': me.address, 'pk': b64u(me.publicKey), 'sig': b64u(await me.sign(Qssl.authInput(th, me.address))),
                  'device': device, 'ttl': ttlMinutes,
                };
          return await _finish(w, host, port, id, s, sid, th, auth);
        } finally {
          kem.erase();
        }
      });

  /// 断线恢复：不需要私钥。服务器换了地址时传入新的；对方必须证明是同一台服务器才能恢复。
  Future<GwSession> resume([String? newHost, int? newPort]) => _resume(newHost ?? host, newPort ?? port);

  Future<GwSession> _resume(String host, int port) => _guard(host, port, (w) async {
        final rid = _rid;
        if (rid == null) throw GwError(GwError.resumeInvalid, '这个会话不能恢复');
        w.add(Qssl.preface);
        final kem = _Kem();
        try {
          final cr = randomBytes(32);
          w.add(Qssl.outer(Qssl.resumeHello,
              _json({'id': id, 'rid': b64u(rid), 'cr': b64u(cr), 'ek': b64u(kem.ek), 'mac': b64u(Qssl.binder(_secret, rid, cr, kem.ek))})));
          final j = _parse(await _expect(w, Qssl.resumeAccept));
          final sr = _b(j, 'sr', 32), sid = _b(j, 'sid', 16), ct = _b(j, 'ct', 1568);
          final th = Qssl.resumeTranscript(_th, rid, cr, kem.ek, sr, sid, ct);
          final ss = kem.decapsulate(ct), s = QsslSecrets.resumed(ss, _secret, th);
          ss.fillRange(0, ss.length, 0);
          return await _finish(w, host, port, id, s, sid, th, {'resume': true});
        } finally {
          kem.erase();
        }
      });

  static Future<GwSession> _finish(_Wire w, String host, int port, String id, QsslSecrets s, Uint8List sid, Uint8List th, Map<String, Object?> auth) async {
    final tx = QsslDirection(sid, 0, s.c2s), rx = QsslDirection(sid, 1, s.s2c);
    w.add(tx.seal(Qssl.auth, 0, _json(auth), cf: Qssl.finished(s.finC, th)));
    final f = rx.open(await _expect(w, Qssl.record), expectCf: Qssl.finished(s.finS, th));
    final m = _parse(f.payload);
    if (f.type != Qssl.authOk) throw _errorOf(m);
    return GwSession._(GwConn._(w, tx, rx).._start(), m, host, port, id, s.resume, th);
  }

  static Future<GwSession> _guard(String host, int port, Future<GwSession> Function(_Wire) f) async {
    final w = await _Wire.dial(host, port);
    try {
      return await f(w).timeout(const Duration(seconds: 30), onTimeout: () => throw GwError(0, '握手超时'));
    } on GwError {
      w.close();
      rethrow;
    } catch (e) {
      w.close();
      throw GwError(14, '握手失败：$e');
    }
  }

  static Future<Uint8List> _expect(_Wire w, int type) async {
    final (t, b) = await w.next();
    if (t == Qssl.error) throw _errorOf(_parse(b));
    if (t != type) throw QsslProtocolError('期望外层帧 $type，收到 $t');
    return b;
  }

  static Uint8List _b(Map<String, dynamic> m, String k, int len) {
    final v = m[k];
    if (v is String) {
      final b = unb64u(v);
      if (b.length == len) return b;
    }
    throw QsslProtocolError('字段 $k 无效');
  }

  static bool _verify(Uint8List pk, Uint8List msg, Uint8List sig) {
    final v = oqs.Signature.create('ML-DSA-87');
    try {
      return v.verify(msg, sig, pk);
    } finally {
      v.dispose();
    }
  }
}

/// 一次握手用的临时 ML-KEM-1024 密钥。
class _Kem {
  final Uint8List ek, _dk;
  _Kem._(this.ek, this._dk);
  factory _Kem() {
    final k = oqs.KEM.create('ML-KEM-1024');
    try {
      final kp = k.generateKeyPair();
      return _Kem._(Uint8List.fromList(kp.publicKey), Uint8List.fromList(kp.secretKey));
    } finally {
      k.dispose();
    }
  }
  Uint8List decapsulate(Uint8List ct) {
    final k = oqs.KEM.create('ML-KEM-1024');
    try {
      return Uint8List.fromList(k.decapsulate(ct, _dk));
    } finally {
      k.dispose();
    }
  }

  void erase() => _dk.fillRange(0, _dk.length, 0);
}
