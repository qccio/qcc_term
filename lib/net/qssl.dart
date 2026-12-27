import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../i18n/text.dart';
import 'gcm.dart';
import 'sha3.dart';

/// 流式绑定 qssl-stream/1 的密码学与编解码，与 Java qcc.auth.ssl.QsslStream 逐字节一致（同一份向量核对）。

/// 网关返回的错误。code 见规范 6.1；19 = 本机读写错误，0 = 网络中断。
class GwError implements Exception {
  static const badMessage = 5, relayDenied = 12, tooOld = 101, notAuthorised = 4, sessionExpired = 8, overloaded = 11, permission = 13, limit = 15, revoked = 16, unavailable = 17, resumeInvalid = 18, io = 19, stopping = 20;
  final int code;
  final String message;
  final int retryAfterMs;
  
  /// 网关返回的原文（中文），用来识别具体原因；[message] 已经是界面语言
  final String raw;
  GwError(this.code, this.message, [this.retryAfterMs = 0, this.raw = '']);

  /// 证书没有授权时，网关附带的提醒：还剩几次、或已经封锁多久。没有就是空
  String get warning => raw.startsWith('证书未授权') ? '\n$message' : '';
  @override
  String toString() => message;
}

/// 协议错误：必须断开连接。
class QsslProtocolError extends GwError {
  QsslProtocolError(String m) : super(14, m);
}

Uint8List ascii8(String s) => Uint8List.fromList(ascii.encode(s));
String b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');
Uint8List unb64u(String s) {
  if (s.contains('=')) throw FormatException(tr('base64url 不应带填充'));
  return base64Url.decode(base64Url.normalize(s));
}

String hexOf(List<int> b) => [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

final Random _rnd = Random.secure();
Uint8List randomBytes(int n) => Uint8List.fromList([for (var i = 0; i < n; i++) _rnd.nextInt(256)]);

bool equalBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// QCC 地址 = Base58(0x3A ‖ SHA3(公钥)[0..20) ‖ 校验 4 字节)
String qccAddressOf(List<int> pk) {
  const abc = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';
  final p = [0x3A, ...Sha3.hash(pk).sublist(0, 20)];
  final raw = [...p, ...Sha3.hash(Sha3.hash(p)).sublist(0, 4)];
  var n = raw.fold(BigInt.zero, (BigInt v, b) => (v << 8) | BigInt.from(b));
  final s = StringBuffer();
  while (n > BigInt.zero) {
    s.write(abc[(n % BigInt.from(58)).toInt()]);
    n = n ~/ BigInt.from(58);
  }
  return s.toString().split('').reversed.join();
}

Uint8List hkdfExpand(List<int> prk, String label, int n) {
  final out = BytesBuilder();
  var t = Uint8List(0);
  for (var i = 1; out.length < n; i++) {
    t = Sha3.hmac(prk, [t, ascii8(label), [i]]);
    out.add(t);
  }
  return Uint8List.sublistView(out.toBytes(), 0, n);
}

class QsslSecrets {
  final Uint8List c2s, s2c, resume, finC, finS;
  QsslSecrets._(this.c2s, this.s2c, this.resume, this.finC, this.finS);

  static QsslSecrets _prk(Uint8List prk) => QsslSecrets._(
      hkdfExpand(prk, 'QSSL1 stream c2s', 32), hkdfExpand(prk, 'QSSL1 stream s2c', 32), hkdfExpand(prk, 'QSSL1 stream resume', 32),
      hkdfExpand(prk, 'QSSL1 stream client finished', 32), hkdfExpand(prk, 'QSSL1 stream server finished', 32));

  factory QsslSecrets(List<int> ss, List<int> th) => _prk(Sha3.hmac(th, [ss]));
  factory QsslSecrets.resumed(List<int> ss, List<int> old, List<int> th2) => _prk(Sha3.hmac(th2, [ss, old]));
}

class Qssl {
  Qssl._();
  static const magic = 'QSSL1', suite = 'QSSL1-MLKEM1024-MLDSA87-AES256GCM-SHA3256';
  static final Uint8List preface = ascii8('QSSLS/1\n');

  // 外层帧
  static const clientHello = 1, serverHello = 2, resumeHello = 3, resumeAccept = 4, record = 0x10, error = 0x7f;
  // 内层帧
  static const open = 1, opened = 2, reset = 3, data = 4, eof = 5, window = 6, ctrl = 7;
  static const ping = 0x10, pong = 0x11, rekey = 0x12, goaway = 0x13, auth = 0x14, authOk = 0x15;

  static const maxData = 32 * 1024, maxJson = 64 * 1024, initialWindow = 256 * 1024, maxWindow = 4 << 20;
  static const maxOuter = 1 + 16 + 9 + 32 + 7 + maxJson + 0xffff + 16;

  static Uint8List outer(int type, List<int> body) {
    final o = Uint8List(5 + body.length);
    ByteData.sublistView(o)
      ..setUint32(0, 1 + body.length)
      ..setUint8(4, type);
    o.setAll(5, body);
    return o;
  }

  static List<int> _lp(List<int> b) => [...(Uint8List(4)..buffer.asByteData().setUint32(0, b.length)), ...b];

  static Uint8List transcript(
          {required List<int> cr, required String id, required List<int> ek, required List<int> sr, required List<int> sid, required List<int> ct,
          required String addr, required List<int> pk, required bool isPublic, required String ref}) =>
      Sha3.hash([
        ...ascii8('QSSL1 transcript'), ..._lp(utf8.encode(magic)), ..._lp(utf8.encode(suite)), ...cr, ..._lp(utf8.encode(id)), ..._lp(utf8.encode('node')), ..._lp(ek),
        ...sr, ...sid, ..._lp(ct), ..._lp(utf8.encode(addr)), ..._lp(pk), isPublic ? 1 : 0, ..._lp(utf8.encode(ref)),
      ]);

  static Uint8List sigInput(List<int> th) => Uint8List.fromList([...ascii8('QSSL1 server signature'), ...th]);
  static Uint8List authInput(List<int> th, String addr) => Uint8List.fromList([...ascii8('QSSL1 stream client auth'), ...th, ..._lp(utf8.encode(addr))]);
  static Uint8List finished(List<int> key, List<int> th) => Sha3.hmac(key, [ascii8('QSSL1 stream finished'), th]);
  static Uint8List binder(List<int> resume, List<int> rid, List<int> cr, List<int> ek) =>
      Sha3.hmac(hkdfExpand(resume, 'QSSL1 stream binder', 32), [ascii8('QSSL1 stream resume hello'), rid, cr, _lp(ek)]);
  static Uint8List resumeTranscript(List<int> prev, List<int> rid, List<int> cr, List<int> ek, List<int> sr, List<int> sid, List<int> ct) =>
      Sha3.hash([...ascii8('QSSL1 stream resume transcript'), ...prev, ...rid, ...cr, ..._lp(ek), ...sr, ...sid, ..._lp(ct)]);

  static int shellPad(int n) => (32 - n % 32) % 32;
}

class QsslFrame {
  final int type, stream;
  final Uint8List payload;
  QsslFrame(this.type, this.stream, this.payload);
}

/// 一个方向的加密状态：seq 严格 0,1,2…；REKEY 之后换下一把密钥。
class QsslDirection {
  static const _head = 25;
  final Uint8List _sid;
  final int _dir;
  Uint8List _secret;
  late AesGcm _gcm;
  late Uint8List _iv;
  int seq = 0, _records = 0, _bytes = 0;
  final Stopwatch _age = Stopwatch()..start();

  QsslDirection(List<int> sid, this._dir, List<int> secret)
      : _sid = Uint8List.fromList(sid),
        _secret = Uint8List.fromList(secret) {
    _keys();
  }

  void _keys() {
    final k = hkdfExpand(_secret, 'QSSL1 stream key', 32);
    _gcm = AesGcm(k);
    k.fillRange(0, 32, 0);
    _iv = hkdfExpand(_secret, 'QSSL1 stream iv', 12);
  }

  Uint8List _nonce() {
    final n = Uint8List.fromList(_iv), d = ByteData.sublistView(n);
    d.setInt64(4, d.getInt64(4) ^ seq);
    return n;
  }

  Uint8List _aad(int flags) {
    final a = Uint8List(12 + 16 + 1 + 8 + 1)..setAll(0, ascii8('QSSL1 record'));
    a.setAll(12, _sid);
    a[28] = _dir;
    ByteData.sublistView(a).setInt64(29, seq);
    a[37] = flags;
    return a;
  }

  bool get needRekey => _records >= (1 << 20) ~/ 8 * 7 || _bytes >= (1 << 30) ~/ 8 * 7 || _age.elapsedMilliseconds >= 3600000 ~/ 8 * 7;

  void _advance(int type, int n) {
    seq++;
    _records++;
    _bytes += n;
    if (type == Qssl.rekey) {
      final next = hkdfExpand(_secret, 'QSSL1 stream next', 32);
      _secret.fillRange(0, 32, 0);
      _gcm.erase();
      _secret = Uint8List.fromList(next);
      _keys();
      _records = _bytes = 0;
      _age.reset();
    }
  }

  /// 直接返回可发送的外层帧（长度 ‖ RECORD ‖ 记录）。
  Uint8List seal(int type, int stream, Uint8List payload, {int pad = 0, Uint8List? cf}) {
    if ((cf != null) != (seq == 0)) throw StateError(tr('Finished 必须且只能在 seq 0'));
    final c = cf?.length ?? 0, n = 7 + payload.length + pad, body = 1 + _head + c + n + 16;
    final o = Uint8List(4 + body), d = ByteData.sublistView(o);
    d.setUint32(0, body);
    o[4] = Qssl.record;
    o.setAll(5, _sid);
    d.setInt64(21, seq);
    o[29] = cf == null ? 0 : 1;
    if (cf != null) o.setAll(30, cf);
    final p = 30 + c;
    o[p] = type;
    d.setUint32(p + 1, stream);
    d.setUint16(p + 5, pad);
    o.setAll(p + 7, payload);
    _gcm.sealInPlace(_nonce(), _aad(o[29]), o, p, n);
    _advance(type, n);
    return o;
  }

  QsslFrame open(Uint8List w, {Uint8List? expectCf}) {
    if (w.length < _head + 16) throw QsslProtocolError(tr('记录过短'));
    if (!equalBytes(Uint8List.sublistView(w, 0, 16), _sid)) throw QsslProtocolError(tr('sid 不符'));
    final d = ByteData.sublistView(w), flags = w[24];
    if (d.getInt64(16) != seq) throw QsslProtocolError(tr('记录顺序错误'));
    if (flags != (seq == 0 ? 1 : 0)) throw QsslProtocolError(tr('Finished 必须且只能在 seq 0'));
    var p = _head;
    if (flags == 1) {
      if (w.length < p + 32 + 16 || expectCf == null || !equalBytes(Uint8List.sublistView(w, p, p + 32), expectCf)) throw QsslProtocolError(tr('Finished 校验失败'));
      p += 32;
    }
    if (_records >= 1 << 20 || _bytes >= 1 << 30) throw QsslProtocolError(tr('对方超过单把密钥上限仍未换钥'));
    final x = _gcm.open(_nonce(), _aad(flags), w, p, w.length);
    if (x == null) throw QsslProtocolError(tr('解密失败'));
    if (x.length < 7) throw QsslProtocolError(tr('内层帧过短'));
    final xd = ByteData.sublistView(x), type = x[0], pad = xd.getUint16(5), n = x.length - 7 - pad;
    if (n < 0 || n > (type == Qssl.data ? Qssl.maxData : Qssl.maxJson)) throw QsslProtocolError(tr('内层帧长度错误'));
    for (var i = x.length - pad; i < x.length; i++) {
      if (x[i] != 0) throw QsslProtocolError(tr('填充必须全为 0'));
    }
    final f = QsslFrame(type, xd.getUint32(1), Uint8List.sublistView(x, 7, 7 + n));
    if (type == Qssl.rekey && (f.stream != 0 || n != 0)) throw QsslProtocolError(tr('REKEY 帧格式错误'));
    _advance(type, x.length);
    return f;
  }

  void erase() {
    _secret.fillRange(0, 32, 0);
    _gcm.erase();
  }
}
