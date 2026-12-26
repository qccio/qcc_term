import 'dart:typed_data';

/// SHA3-256（64 位整数实现，可分段输入）。只用于原生平台：Web 的整数没有 64 位。
class Sha3 {
  static const _rate = 136;
  static final Int64List _rc = _consts();
  static const _rot = [1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44];
  static const _pil = [10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1];

  static Int64List _consts() {
    final r = Int64List(24);
    var l = 1;
    for (var i = 0; i < 24; i++) {
      var c = 0;
      for (var j = 0; j < 7; j++) {
        if ((l & 1) != 0) c ^= 1 << ((1 << j) - 1);
        l = (l << 1) ^ ((l & 0x80) != 0 ? 0x171 : 0);
      }
      r[i] = c;
    }
    return r;
  }

  final Int64List _a = Int64List(25), _c = Int64List(5);
  final Uint8List _b = Uint8List(_rate);
  int _n = 0;

  static Uint8List hash(List<int> d) => (Sha3()..add(d)).finish();

  static Uint8List hmac(List<int> key, List<List<int>> parts) {
    final k = Uint8List(_rate)..setAll(0, key.length > _rate ? hash(key) : key);
    final i = Sha3()..add([for (final x in k) x ^ 0x36]);
    parts.forEach(i.add);
    return (Sha3()
          ..add([for (final x in k) x ^ 0x5c])
          ..add(i.finish()))
        .finish();
  }

  void add(List<int> d) {
    var p = 0;
    while (p < d.length) {
      final n = d.length - p < _rate - _n ? d.length - p : _rate - _n;
      _b.setRange(_n, _n + n, d, p);
      p += n;
      _n += n;
      if (_n == _rate) _absorb();
    }
  }

  void _absorb() {
    final v = ByteData.sublistView(_b);
    for (var i = 0; i < _rate ~/ 8; i++) {
      _a[i] ^= v.getInt64(i * 8, Endian.little);
    }
    _f();
    _n = 0;
  }

  Uint8List finish() {
    _b.fillRange(_n, _rate, 0);
    _b[_n] ^= 6;
    _b[_rate - 1] ^= 0x80;
    _absorb();
    final o = Uint8List(32), v = ByteData.sublistView(o);
    for (var i = 0; i < 4; i++) {
      v.setInt64(i * 8, _a[i], Endian.little);
    }
    return o;
  }

  void _f() {
    final a = _a, c = _c;
    for (var r = 0; r < 24; r++) {
      for (var i = 0; i < 5; i++) {
        c[i] = a[i] ^ a[i + 5] ^ a[i + 10] ^ a[i + 15] ^ a[i + 20];
      }
      for (var i = 0; i < 5; i++) {
        final x = c[(i + 1) % 5], t = c[(i + 4) % 5] ^ ((x << 1) | (x >>> 63));
        a[i] ^= t;
        a[i + 5] ^= t;
        a[i + 10] ^= t;
        a[i + 15] ^= t;
        a[i + 20] ^= t;
      }
      var t = a[1];
      for (var i = 0; i < 24; i++) {
        final j = _pil[i], n = _rot[i], x = a[j];
        a[j] = (t << n) | (t >>> (64 - n));
        t = x;
      }
      for (var j = 0; j < 25; j += 5) {
        final a0 = a[j], a1 = a[j + 1], a2 = a[j + 2], a3 = a[j + 3], a4 = a[j + 4];
        a[j] = a0 ^ (~a1 & a2);
        a[j + 1] = a1 ^ (~a2 & a3);
        a[j + 2] = a2 ^ (~a3 & a4);
        a[j + 3] = a3 ^ (~a4 & a0);
        a[j + 4] = a4 ^ (~a0 & a1);
      }
      a[0] ^= _rc[r];
    }
  }
}
