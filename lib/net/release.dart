import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:liboqs/liboqs.dart' as oqs;

import '../i18n/text.dart';
import 'qssl.dart';

/// 网关安装包的发布签名，与网关 qcc.gateway.Release 相同。
/// 发布者地址。为空 = 不核对发布签名（只有自己编译、自己发布测试包时才这样）。
const releaseAddress = 'QXwepeSPEVNS4F22QL4xKTMgDyv8cwode8';
const releaseUrl = 'https://github.com/qccio/qcc_gateway/releases';

class ReleaseInfo {
  final String version, file, sha256;
  ReleaseInfo._(this.version, this.file, this.sha256);

  String get url => '$releaseUrl/download/v$version/$file';

  static ReleaseInfo verify(String sigJson, [String address = releaseAddress]) {
    final Map<String, dynamic> j;
    final Uint8List pk, sig;
    try {
      j = jsonDecode(sigJson) as Map<String, dynamic>;
      pk = unb64u('${j['key']}');
      sig = unb64u('${j['sig']}');
    } catch (_) {
      throw GwError(GwError.badMessage, tr('签名文件格式不正确'));
    }
    final v = '${j['version']}', f = '${j['file']}', h = '${j['sha256']}';
    if (address.isEmpty) throw GwError(GwError.badMessage, tr('这个版本没有内置发布者地址，无法核对签名'));
    if (j['product'] != 'qcc_gateway' || !RegExp(r'^\d{1,4}\.\d{1,4}\.\d{1,4}$').hasMatch(v) || !RegExp(r'^[A-Za-z0-9._-]{1,80}$').hasMatch(f) || !RegExp(r'^[0-9a-f]{64}$').hasMatch(h)) {
      throw GwError(GwError.badMessage, tr('签名文件内容无效'));
    }
    if (pk.length != 2592 || sig.length != 4627 || qccAddressOf(pk) != address) throw GwError(GwError.badMessage, tr('安装包不是由官方发布者签名'));
    final o = oqs.Signature.create('ML-DSA-87');
    try {
      if (!o.verify(Uint8List.fromList(utf8.encode('QCC-RELEASE/1\nqcc_gateway\n$v\n$f\n$h\n')), sig, pk)) throw GwError(GwError.badMessage, tr('安装包签名无效'));
    } finally {
      o.dispose();
    }
    return ReleaseInfo._(v, f, h);
  }

  /// 取最新正式版的签名文件并核对（安装包本身由服务器下载，再核对哈希）。
  static Future<ReleaseInfo> latest(String arch) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final r = await (await c.getUrl(Uri.parse('$releaseUrl/latest/download/qcc_gateway-$arch.tar.gz.sig'))).close();
      if (r.statusCode != 200) throw GwError(0, tr('取不到官方安装包信息（HTTP {0}）', [r.statusCode]));
      final b = BytesBuilder();
      await for (final x in r) {
        b.add(x);
        if (b.length > 65536) throw GwError(0, tr('官方安装包信息过大'));
      }
      final i = verify(utf8.decode(b.takeBytes()));
      if (i.file != 'qcc_gateway-$arch.tar.gz') throw GwError(GwError.badMessage, tr('签名文件与处理器不符'));
      return i;
    } on IOException catch (e) {
      throw GwError(0, tr('连不上 GitHub：{0}', [e]));
    } finally {
      c.close(force: true);
    }
  }
}
