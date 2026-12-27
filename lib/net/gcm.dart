import 'dart:typed_data';

import '../i18n/text.dart';

/// AES-256-GCM（12 字节 nonce，16 字节标签），针对大文件传输写的查表实现：
/// pointycastle 的 GCM 太慢，撑不起文件传输。结果与标准一致（test/net_test.dart 用独立向量核对）。
/// 一个对象对应一把密钥，密钥表只展开一次。
class AesGcm {
  static final Uint8List _s = Uint8List(256);
  static final Uint32List _t0 = Uint32List(256), _t1 = Uint32List(256), _t2 = Uint32List(256), _t3 = Uint32List(256);
  static final Int64List _rem = _tables();

  static Int64List _tables() {
    var p = 1, q = 1;
    _s[0] = 0x63;
    do {
      p = (p ^ (p << 1) ^ ((p & 0x80) != 0 ? 0x11b : 0)) & 0xff;
      q ^= q << 1;
      q ^= q << 2;
      q ^= q << 4;
      q &= 0xff;
      if ((q & 0x80) != 0) q ^= 0x09;
      int r(int x, int n) => ((x << n) | (x >> (8 - n))) & 0xff;
      _s[p] = q ^ r(q, 1) ^ r(q, 2) ^ r(q, 3) ^ r(q, 4) ^ 0x63;
    } while (p != 1);
    for (var i = 0; i < 256; i++) {
      final s = _s[i], s2 = ((s << 1) ^ ((s & 0x80) != 0 ? 0x11b : 0)) & 0xff, s3 = s2 ^ s;
      final t = (s2 << 24) | (s << 16) | (s << 8) | s3;
      _t0[i] = t;
      _t1[i] = (t >>> 8) | (t << 24);
      _t2[i] = (t >>> 16) | (t << 16);
      _t3[i] = (t >>> 24) | (t << 8);
    }
    final rem = Int64List(256);
    for (var i = 0; i < 256; i++) {
      var h = 0, l = i;
      for (var k = 0; k < 8; k++) {
        final c = l & 1;
        l = (h << 63) | (l >>> 1);
        h = h >>> 1;
        if (c != 0) h ^= 0xe1 << 56;
      }
      rem[i] = h;
    }
    return rem;
  }

  final Uint32List _k = Uint32List(60);
  final Int64List _hh = Int64List(256), _hl = Int64List(256);
  final Uint32List _o = Uint32List(4);
  int _zh = 0, _zl = 0;

  AesGcm(Uint8List key) {
    if (key.length != 32) throw ArgumentError(tr('AES-256 密钥必须是 32 字节'));
    _rem.length;
    final kd = ByteData.sublistView(key);
    for (var i = 0; i < 8; i++) {
      _k[i] = kd.getUint32(i * 4);
    }
    int sub(int w) => (_s[(w >>> 24) & 255] << 24) | (_s[(w >>> 16) & 255] << 16) | (_s[(w >>> 8) & 255] << 8) | _s[w & 255];
    var rc = 1;
    for (var i = 8; i < 60; i++) {
      var t = _k[i - 1];
      if (i % 8 == 0) {
        t = sub(((t << 8) | (t >>> 24)) & 0xffffffff) ^ (rc << 24);
        rc = (rc << 1) ^ ((rc & 0x80) != 0 ? 0x11b : 0);
      } else if (i % 8 == 4) {
        t = sub(t);
      }
      _k[i] = _k[i - 8] ^ t;
    }
    _enc(0, 0, 0, 0);
    var h = (_o[0] << 32) | _o[1], l = (_o[2] << 32) | _o[3];
    for (var i = 128; i > 0; i >>= 1) {
      _hh[i] = h;
      _hl[i] = l;
      final c = l & 1;
      l = (h << 63) | (l >>> 1);
      h = h >>> 1;
      if (c != 0) h ^= 0xe1 << 56;
    }
    for (var i = 2; i < 256; i <<= 1) {
      for (var j = 1; j < i; j++) {
        _hh[i + j] = _hh[i] ^ _hh[j];
        _hl[i + j] = _hl[i] ^ _hl[j];
      }
    }
  }

  void erase() {
    _k.fillRange(0, 60, 0);
    _hh.fillRange(0, 256, 0);
    _hl.fillRange(0, 256, 0);
  }

  void _enc(int a, int b, int c, int d) {
    final k = _k, t0 = _t0, t1 = _t1, t2 = _t2, t3 = _t3, s = _s;
    a ^= k[0];
    b ^= k[1];
    c ^= k[2];
    d ^= k[3];
    var i = 4;
    while (i < 56) {
      final e = t0[(a >>> 24) & 255] ^ t1[(b >>> 16) & 255] ^ t2[(c >>> 8) & 255] ^ t3[d & 255] ^ k[i];
      final f = t0[(b >>> 24) & 255] ^ t1[(c >>> 16) & 255] ^ t2[(d >>> 8) & 255] ^ t3[a & 255] ^ k[i + 1];
      final g = t0[(c >>> 24) & 255] ^ t1[(d >>> 16) & 255] ^ t2[(a >>> 8) & 255] ^ t3[b & 255] ^ k[i + 2];
      final h = t0[(d >>> 24) & 255] ^ t1[(a >>> 16) & 255] ^ t2[(b >>> 8) & 255] ^ t3[c & 255] ^ k[i + 3];
      a = e;
      b = f;
      c = g;
      d = h;
      i += 4;
    }
    _o[0] = ((s[(a >>> 24) & 255] << 24) | (s[(b >>> 16) & 255] << 16) | (s[(c >>> 8) & 255] << 8) | s[d & 255]) ^ k[56];
    _o[1] = ((s[(b >>> 24) & 255] << 24) | (s[(c >>> 16) & 255] << 16) | (s[(d >>> 8) & 255] << 8) | s[a & 255]) ^ k[57];
    _o[2] = ((s[(c >>> 24) & 255] << 24) | (s[(d >>> 16) & 255] << 16) | (s[(a >>> 8) & 255] << 8) | s[b & 255]) ^ k[58];
    _o[3] = ((s[(d >>> 24) & 255] << 24) | (s[(a >>> 16) & 255] << 16) | (s[(b >>> 8) & 255] << 8) | s[c & 255]) ^ k[59];
  }

  void _mul(int h, int l) {
    final hh = _hh, hl = _hl, rem = _rem;
    var zh = hh[l & 255], zl = hl[l & 255];
    for (var i = 8; i < 64; i += 8) {
      final r = zl & 255, x = (l >>> i) & 255;
      zl = ((zh << 56) | (zl >>> 8)) ^ hl[x];
      zh = (zh >>> 8) ^ rem[r] ^ hh[x];
    }
    for (var i = 0; i < 64; i += 8) {
      final r = zl & 255, x = (h >>> i) & 255;
      zl = ((zh << 56) | (zl >>> 8)) ^ hl[x];
      zh = (zh >>> 8) ^ rem[r] ^ hh[x];
    }
    _zh = zh;
    _zl = zl;
  }

  void _hash(Uint8List b, int off, int len) {
    final d = ByteData.sublistView(b, off, off + len);
    var i = 0;
    for (; i + 16 <= len; i += 16) {
      _mul(_zh ^ d.getInt64(i), _zl ^ d.getInt64(i + 8));
    }
    if (i < len) {
      final t = Uint8List(16)..setRange(0, len - i, b, off + i);
      final td = ByteData.sublistView(t);
      _mul(_zh ^ td.getInt64(0), _zl ^ td.getInt64(8));
    }
  }

  /// CTR：计数器从 2 开始。in 与 out 可以是同一缓冲区的同一位置。
  void _ctr(ByteData n, Uint8List src, int so, Uint8List dst, int d0, int len) {
    final a = n.getUint32(0), b = n.getUint32(4), c = n.getUint32(8), o = _o;
    final s = ByteData.sublistView(src, so, so + len), d = ByteData.sublistView(dst, d0, d0 + len);
    var ctr = 2, i = 0;
    for (; i + 16 <= len; i += 16) {
      _enc(a, b, c, ctr++);
      d.setInt64(i, s.getInt64(i) ^ ((o[0] << 32) | o[1]));
      d.setInt64(i + 8, s.getInt64(i + 8) ^ ((o[2] << 32) | o[3]));
    }
    if (i < len) {
      _enc(a, b, c, ctr);
      for (var j = 0; i < len; i++, j++) {
        dst[d0 + i] = src[so + i] ^ ((o[j >> 2] >>> (24 - 8 * (j & 3))) & 255);
      }
    }
  }

  void _tag(ByteData n, Uint8List aad, Uint8List ct, int off, int len, ByteData out) {
    _zh = _zl = 0;
    _hash(aad, 0, aad.length);
    _hash(ct, off, len);
    _mul(_zh ^ (aad.length * 8), _zl ^ (len * 8));
    _enc(n.getUint32(0), n.getUint32(4), n.getUint32(8), 1);
    out.setInt64(0, _zh ^ ((_o[0] << 32) | _o[1]));
    out.setInt64(8, _zl ^ ((_o[2] << 32) | _o[3]));
  }

  /// 加密 buf[off, off+len)（原地），标签写在其后 16 字节。
  void sealInPlace(Uint8List nonce, Uint8List aad, Uint8List buf, int off, int len) {
    final n = ByteData.sublistView(nonce);
    _ctr(n, buf, off, buf, off, len);
    _tag(n, aad, buf, off, len, ByteData.sublistView(buf, off + len, off + len + 16));
  }

  /// 解密 密文 ‖ 标签；认证失败返回 null（先验证后解密）。
  Uint8List? open(Uint8List nonce, Uint8List aad, Uint8List buf, int off, int end) {
    final len = end - off - 16;
    if (len < 0) return null;
    final n = ByteData.sublistView(nonce), t = Uint8List(16);
    _tag(n, aad, buf, off, len, ByteData.sublistView(t));
    var bad = 0;
    for (var i = 0; i < 16; i++) {
      bad |= t[i] ^ buf[off + len + i];
    }
    if (bad != 0) return null;
    final out = Uint8List(len);
    _ctr(n, buf, off, out, 0, len);
    return out;
  }
}
