import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:qcc_core/qcc_core.dart';

import '../i18n/text.dart';

/// 一张登录证书（ML-DSA-87 密钥对）的公开部分。
class Cert {
  final String address, nick;
  final String? pub; // 公钥 hex。最早版本创建的没有记录，下次登录时补上
  const Cert(this.address, this.nick, this.pub);

  /// 名称；没有起名时用地址结尾区分
  String get name => nick.isEmpty ? tr('证书 …{0}', [address.substring(address.length - 6)]) : nick;

  /// 文件名（不含扩展名）
  String get fileName => nick.isEmpty ? 'qcc_term' : nick;
}

/// 登录证书库。每台服务器可以用不同的证书。
/// 本机安全区只存种子（24 个助记词，仅程序内部使用，界面从不显示）与公钥。
/// 不存私钥和登录密码（第 25 个词），也不存能快速验证密码的数据：每次登录都要输入，在内存里派生，签完即擦除。
/// 备份与恢复只用加密的登录文件 / 二维码（qcc_core QccTransfer V4，与 Qmail / qcc_flutter 互通）。
class Vault extends ChangeNotifier {
  static const _old = 'qcc_term_identity_v1', _key = 'qcc_term_certs_v2';
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.unlocked_this_device),
    mOptions: MacOsOptions(accessibility: KeychainAccessibility.unlocked_this_device),
  );

  List<Cert> certs = const [];
  Cert? of(String address) => certs.where((c) => c.address == address).firstOrNull;

  Future<void> load() async {
    var l = await _read();
    final old = await _storage.read(key: _old);
    if (old != null) {
      // 旧版本只有一张：搬到新的列表，确认写入成功后才删除旧记录
      final j = jsonDecode(old) as Map<String, dynamic>;
      if (!l.any((x) => x['address'] == j['address'])) {
        l = [j, ...l];
        await _write(l);
      }
      if (!(await _read()).any((x) => x['address'] == j['address'])) throw StateError(tr('登录证书迁移失败，旧记录仍然保留'));
      await _storage.delete(key: _old);
    }
    _set(l);
  }

  Future<List<Map<String, dynamic>>> _read() async {
    final s = await _storage.read(key: _key);
    return s == null ? [] : [for (final x in jsonDecode(s) as List) x as Map<String, dynamic>];
  }

  Future<void> _write(List<Map<String, dynamic>> l) => _storage.write(key: _key, value: jsonEncode(l));

  void _set(List<Map<String, dynamic>> l) {
    certs = [for (final j in l) Cert('${j['address']}', '${j['nick'] ?? ''}', j['pub'] as String?)];
    notifyListeners();
  }

  /// 钥匙串能否写入与读回；不能则抛出系统错误。
  Future<void> check() async {
    const k = 'qcc_term_probe';
    await _storage.write(key: k, value: '1');
    final v = await _storage.read(key: k);
    await _storage.delete(key: k);
    if (v != '1') throw StateError(tr('写入后读不到内容'));
  }

  /// 保存证书；同一地址覆盖原来的。[address] 必须是 [mnemonic] + 登录密码派生的地址（调用方已核对）。
  Future<void> save({required String mnemonic, required String address, required String publicKeyHex, String nick = ''}) async {
    final l = await _read(), j = {'address': address, 'nick': nick, 'pub': publicKeyHex, 'mnemonic': QccKeys.normalize(mnemonic)};
    final i = l.indexWhere((x) => x['address'] == address);
    i < 0 ? l.add(j) : l[i] = j;
    await _write(l);
    _set(l);
  }

  /// 登录密码错误时返回 null。用完必须 wipe()。
  Future<QccKeyPair?> unlock(String address, String password) async {
    final l = await _read(), j = l.where((x) => x['address'] == address).firstOrNull;
    if (j == null) throw StateError(tr('本机没有这张证书'));
    final k = await QccKeys.fromMnemonic('${j['mnemonic']}', password);
    if (k.address != address) {
      k.wipe();
      return null;
    }
    if (j['pub'] == null) {
      j['pub'] = k.publicKeyHex;
      await _write(l);
      _set(l);
    }
    return k;
  }

  /// 公钥文件（*.dsapublic）内容，放到服务器的 authorized 目录。公开信息。最早版本的证书还没有登录过时为 null。
  String? publicKeyFile(String address) {
    final c = of(address), p = c?.pub;
    if (c == null || p == null) return null;
    return '# Qcc_term 公钥（公开信息）。可选：users=root,ops  expires=2027-01-31\n'
        'name=${c.fileName.replaceAll(RegExp(r'[\x00-\x1f]'), '')}\naddress=$address\nkey=${base64Url.encode(QccMLDSA87.hexToBytes(p)).replaceAll('=', '')}\n';
  }

  Future<void> remove(String address) async {
    final l = await _read()..removeWhere((x) => x['address'] == address);
    await _write(l);
    _set(l);
  }
}
