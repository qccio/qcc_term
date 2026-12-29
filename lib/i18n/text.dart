import 'dart:convert';

import 'server_text.dart';

/// 界面文字。源码里写中文，{0} {1} 是变量；译文在 assets/i18n/语言.json，随程序发布，运行时不联网。
String tr(String zh, [List<Object?>? args]) => fill(Lang.find(zh), args);

/// 网关返回的中文说明 → 当前语言；认不出的原样显示。
String serverText(String s) {
  if (Lang.code == 'zh-cn') return s;
  final (k, a) = matchServerText(s);
  // 变量里可能还是一句网关的说明，例如“已停止 …。但端口又被占用”
  if (k != null) return tr(k, [for (final x in a) x is String && x.length < s.length ? serverText(x) : x]);
  // “已保存，已在 ufw 放行 9111。注意：…” 这类由几句拼成的，逐句翻译
  final parts = s.split(RegExp(r'(?<=[，。])'));
  if (parts.length < 2) return s;
  final out = StringBuffer();
  for (final p in parts) {
    final (k, a) = matchServerText(p.replaceFirst(RegExp(r'[，。]$'), ''));
    if (k == null) return s;
    out.write('${out.isEmpty ? '' : Lang.isCjk ? '，' : '. '}${tr(k, a)}');
  }
  return '$out';
}

/// 只替换模板里的 {n}：变量内容里即使有 {0} 也不会再被替换。
String fill(String s, List<Object?>? args) => args == null
    ? s
    : s.replaceAllMapped(RegExp(r'\{(\d+)\}'), (m) {
        final i = int.parse(m[1]!);
        return i < args.length ? '${args[i]}' : m[0]!;
      });

/// 列举用的分隔符。
String get listSep => Lang.isCjk ? '、' : ', ';

/// 当前语言与译文。不依赖 Flutter，网络层和命令行测试也能用。
class Lang {
  Lang._();
  static String code = 'zh-cn';
  static Map<String, String> pack = const {}, en = const {};
  static bool get isCjk => code.startsWith('zh') || code == 'ja';

  /// 找不到译文：先用英文，再用中文原文
  static String find(String zh) => code == 'zh-cn' ? zh : pack[zh] ?? en[zh] ?? zh;
}

final _slot = RegExp(r'\{\d+\}');

/// 变量必须与原文一一对应，否则丢弃这一条：漏掉地址、数字的译文会误导操作。
Map<String, String> parsePack(String json) {
  String slots(String s) => ([for (final m in _slot.allMatches(s)) m[0]!]..sort()).join();
  return {
    for (final e in (jsonDecode(json) as Map<String, dynamic>).entries)
      if (e.value is String && (e.value as String).trim().isNotEmpty && slots(e.key) == slots(e.value as String)) e.key: e.value as String
  };
}
