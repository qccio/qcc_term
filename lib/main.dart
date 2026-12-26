import 'package:flutter/material.dart';
import 'package:qcc_core/qcc_core.dart';

import 'model/store.dart';
import 'model/vault.dart';
import 'ui/home.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  QccPassword.allowLegacyNumeric = false; // 不接受 6 位纯数字密码
  final store = AppStore(), vault = Vault();
  String? problem;
  try {
    await store.load();
    await vault.load();
    // 旧版本只有一张证书，全部服务器都用它
    if (vault.certs.length == 1 && store.servers.any((v) => v.cert.isEmpty)) {
      for (final v in store.servers) {
        if (v.cert.isEmpty) v.cert = vault.certs.first.address;
      }
      await store.save();
    }
  } catch (e) {
    problem = '读取本机数据失败：$e';
  }
  runApp(MaterialApp(
    title: 'Qcc_term',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2F9E8F), brightness: Brightness.dark),
      visualDensity: VisualDensity.compact,
      useMaterial3: true,
    ),
    home: HomePage(store: store, vault: vault, problem: problem),
  ));
}
