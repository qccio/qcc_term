import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:qcc_core/qcc_core.dart' show QccCoreText;

import 'text.dart';

export 'text.dart';

class I18n extends ChangeNotifier {
  I18n._();
  static final I18n instance = I18n._();

  /// 与 Qmail 相同的 21 种语言。菜单里只出现已经带有语言包的。
  static const Map<String, String> names = {
    'en': 'English', 'zh-cn': '简体中文', 'zh-hant': '繁體中文', 'ms': 'Bahasa Melayu', 'id': 'Bahasa Indonesia', 'th': 'ไทย', 'vi': 'Tiếng Việt',
    'ja': '日本語', 'ko': '한국어', 'hi': 'हिन्दी', 'bn': 'বাংলা', 'ur': 'اردو', 'ar': 'العربية', 'fa': 'فارسی', 'tr': 'Türkçe', 'es': 'Español',
    'pt': 'Português', 'fr': 'Français', 'de': 'Deutsch', 'it': 'Italiano', 'ru': 'Русский',
  };

  /// 用户的选择；空 = 跟随系统
  String chosen = '';
  List<String> available = const ['zh-cn'];
  String get code => Lang.code;

  static Locale localeOf(String c) => switch (c) {
        'zh-cn' => const Locale('zh', 'CN'),
        'zh-hant' => const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
        _ => Locale(c),
      };
  Locale get locale => localeOf(code);
  List<Locale> get locales => [for (final c in names.keys) localeOf(c)];

  String get _system {
    final l = WidgetsBinding.instance.platformDispatcher.locale, c = l.languageCode.toLowerCase();
    if (c == 'zh') return l.scriptCode == 'Hant' || const {'TW', 'HK', 'MO'}.contains(l.countryCode) ? 'zh-hant' : 'zh-cn';
    return available.contains(c) ? c : 'en';
  }

  /// 启动时调用一次；失败时保持中文。
  Future<void> load(String saved) async {
    QccCoreText.tr = tr;
    try {
      final all = (await AssetManifest.loadFromAssetBundle(rootBundle)).listAssets();
      available = [for (final c in names.keys) if (c == 'zh-cn' || all.contains('assets/i18n/$c.json')) c];
      Lang.en = await _read('en');
      await _use(saved);
    } catch (e) {
      debugPrint('语言包读取失败：$e');
    }
  }

  Future<void> set(String c) async {
    await _use(c);
    notifyListeners();
  }

  Future<void> _use(String c) async {
    chosen = available.contains(c) ? c : '';
    final now = chosen.isEmpty ? _system : chosen;
    Lang.pack = now == 'zh-cn' ? const {} : now == 'en' ? Lang.en : await _read(now);
    Lang.code = now;
  }

  static Future<Map<String, String>> _read(String c) async => parsePack(await rootBundle.loadString('assets/i18n/$c.json'));
}
