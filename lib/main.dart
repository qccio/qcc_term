import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:qcc_core/qcc_core.dart';

import 'i18n/i18n.dart';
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
    await I18n.instance.load(store.language);
    await vault.load();
    // 旧版本只有一张证书，全部服务器都用它
    if (vault.certs.length == 1 && store.servers.any((v) => v.cert.isEmpty)) {
      for (final v in store.servers) {
        if (v.cert.isEmpty) v.cert = vault.certs.first.address;
      }
      await store.save();
    }
  } catch (e) {
    problem = tr('读取本机数据失败：{0}', [e]);
  }
  runApp(QccTermApp(store: store, vault: vault, problem: problem));
}

class QccTermApp extends StatefulWidget {
  final AppStore store;
  final Vault vault;
  final String? problem;
  const QccTermApp({super.key, required this.store, required this.vault, this.problem});
  @override
  State<QccTermApp> createState() => _QccTermAppState();
}

class _QccTermAppState extends State<QccTermApp> {
  @override
  void initState() {
    super.initState();
    I18n.instance.addListener(_language);
  }

  @override
  void dispose() {
    I18n.instance.removeListener(_language);
    super.dispose();
  }

  /// 换语言：整棵界面重画，但不重建状态，打开的终端和连接不受影响。
  void _language() {
    void redraw(Element e) {
      e.markNeedsBuild();
      e.visitChildren(redraw);
    }

    (context as Element).visitChildren(redraw);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Qcc_term',
    locale: I18n.instance.locale,
    supportedLocales: I18n.instance.locales,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2F9E8F), brightness: Brightness.dark),
      visualDensity: VisualDensity.compact,
      useMaterial3: true,
    ),
    home: HomePage(store: widget.store, vault: widget.vault, problem: widget.problem),
  );
}
