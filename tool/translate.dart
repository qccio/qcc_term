// 检查语言包，并用谷歌翻译补齐缺少的语言。只在开发时运行，软件运行时不联网翻译。
//
//   dart run tool/translate.dart --check      只检查：源码里的文字是否都有英文
//   dart run tool/translate.dart              补齐全部语言（只翻译缺少的条目，可以反复运行）
//   dart run tool/translate.dart ja th        只补这几种
//
// 从英文翻译，因为英文到各语言的质量通常比中文好。生成后请人看一遍再发布，尤其是“删除、覆盖、关闭”这类按钮。
import 'dart:convert';
import 'dart:io';

const langs = ['ms', 'id', 'th', 'vi', 'ja', 'ko', 'hi', 'bn', 'ur', 'ar', 'fa', 'tr', 'es', 'pt', 'fr', 'de', 'it', 'ru'];
final cjk = RegExp(r'[\u4e00-\u9fff]'), slot = RegExp(r'\{\d+\}');
String slots(String s) => ([for (final m in slot.allMatches(s)) m[0]!]..sort()).join();
String unescape(String s) => s.replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1] == 'n' ? '\n' : m[1]!);

/// 源码里 tr('…') 的文字，加上网关返回文字的模板。
Set<String> sourceKeys() {
  final keys = <String>{}, re = RegExp(r'''\btr\(\s*(?:'((?:[^'\\]|\\.)*)'|"((?:[^"\\]|\\.)*)")''');
  for (final d in ['lib', '../qcc_core/lib']) {
    if (!Directory(d).existsSync()) {
      stderr.writeln('找不到 $d，跳过');
      continue;
    }
    for (final f in Directory(d).listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart') || f.path.replaceAll('\\', '/').contains('/i18n/')) continue;
      for (final m in re.allMatches(f.readAsStringSync())) {
        keys.add(unescape(m[1] ?? m[2]!));
      }
    }
  }
  final server = File('lib/i18n/server_text.dart').readAsStringSync().split('];').first;
  for (final m in RegExp(r"'((?:[^'\\]|\\.)*)'").allMatches(server)) {
    keys.add(unescape(m[1]!));
  }
  return keys..removeWhere((k) => !k.contains(cjk));
}

File pack(String l) => File('assets/i18n/$l.json');
Map<String, String> read(String l) => pack(l).existsSync() ? (jsonDecode(pack(l).readAsStringSync()) as Map).cast<String, String>() : {};
void save(String l, Map<String, String> m) => pack(l).writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(m)}\n');

final http = HttpClient()..connectionTimeout = const Duration(seconds: 15);
final base = Platform.environment['TRANSLATE_URL'] ?? 'https://translate.googleapis.com/translate_a/single';

Future<String> translate(String s, String to) async {
  final u = Uri.parse(base).replace(queryParameters: {'client': 'gtx', 'sl': 'en', 'tl': to, 'dt': 't', 'q': s});
  final r = await (await http.getUrl(u)).close().timeout(const Duration(seconds: 30));
  final b = await utf8.decodeStream(r);
  if (r.statusCode != 200) throw HttpException('HTTP ${r.statusCode}');
  return [for (final x in (jsonDecode(b) as List)[0] as List) '${(x as List)[0] ?? ''}'].join();
}

Future<void> main(List<String> args) async {
  final keys = sourceKeys(), en = read('en');
  final miss = [for (final k in keys) if (!en.containsKey(k) || slots(en[k]!) != slots(k)) k];
  if (miss.isNotEmpty) {
    print('assets/i18n/en.json 缺少或变量不符（${miss.length} 条），请先补上：');
    miss.forEach(print);
    exit(1);
  }
  print('源码共 ${keys.length} 条文字，英文齐全');
  final hant = read('zh-hant'), noHant = [for (final k in keys) if (!hant.containsKey(k)) k];
  if (noHant.isNotEmpty) print('繁体中文缺 ${noHant.length} 条（缺的显示英文）：\n${noHant.join('\n')}');
  if (args.contains('--check')) exit(0);
  var bad = false;
  for (final l in args.isEmpty ? langs : args) {
    if (!langs.contains(l)) {
      print('不支持的语言：$l（可用：${langs.join(' ')}）');
      exit(1);
    }
    final m = read(l)..removeWhere((k, _) => !keys.contains(k)), todo = [for (final k in keys) if (!m.containsKey(k)) k];
    var fail = 0, next = 0;
    Future<void> worker() async {
      while (next < todo.length) {
        final k = todo[next++], src = en[k]!, body = src.trim();
        for (var i = 0; ; i++) {
          try {
            final t = (await translate(body, l)).trim();
            if (t.isEmpty || slots(t) != slots(body)) throw const FormatException('变量丢失');
            // 首尾空格用于拼接，翻译会丢掉，这里补回
            m[k] = src.replaceFirst(body, t);
            break;
          } on FormatException {
            fail++; // 留空：界面会显示英文
            break;
          } catch (e) {
            if (i == 4) {
              print('\n$l 中断：$e。已完成的已保存，稍后重新运行会接着翻译');
              save(l, m);
              exit(1);
            }
            await Future<void>.delayed(Duration(seconds: 2 << i));
          }
        }
        if (m.length % 50 == 0) stdout.write('\r$l ${m.length}/${keys.length}');
      }
    }

    await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    save(l, m);
    bad |= fail > 0;
    print('\r$l 完成 ${m.length}/${keys.length}${fail > 0 ? '，$fail 条变量不符，显示英文' : ''}');
  }
  if (bad) print('重新运行可以再试一次没有成功的条目');
  exit(0);
}
