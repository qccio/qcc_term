import '../i18n/text.dart';
import 'conn.dart';
import 'deploy.dart';
import 'qssl.dart';

enum KernelState {
  /// 正在运行最新的内核
  ok,

  /// 新内核已经装好，重启后才生效
  reboot,

  /// 软件源里有更新的内核，还没有安装
  update,

  /// 软件源信息太旧，不能说明内核是最新的
  stale,

  /// 判断不了：容器、服务商提供的内核、不认识的系统
  unknown,
}

/// 服务器内核检查。只读取信息，不安装、不重启。
class KernelInfo {
  final KernelState state;

  /// 正在运行、已安装的最新、软件源里可以安装的版本；没有就是空
  final String running, installed, available;

  /// 可安装的版本来自安全更新
  final bool security;

  /// 系统要求重启，但不是因为内核（例如更新了 libc）
  final bool otherReboot;

  /// 在容器里：内核由宿主机决定
  final bool container;

  /// 重启后网关会自动启动。不会的话，关闭了 SSH 的服务器重启后就连不上
  final bool gatewayStarts;

  /// 使用 rpm 的系统（dnf / yum）
  final bool rpm;
  final DateTime? listed;
  const KernelInfo._(this.state, this.running, this.installed, this.available, this.security, this.otherReboot, this.container, this.gatewayStarts, this.rpm, this.listed);

  bool get advise => state == KernelState.update || state == KernelState.reboot;

  /// 列表里的标记；不需要标记时为空
  String get label => switch (state) {
        KernelState.update => security ? tr('建议更新内核（安全更新）') : tr('建议更新内核'),
        KernelState.reboot => otherReboot ? tr('建议重启服务器') : tr('建议重启，启用新内核'),
        KernelState.stale => tr('内核信息过期，点此检查'),
        _ => '',
      };

  /// 建议执行的命令；不需要时为空
  String get command => switch (state) {
        KernelState.update => rpm ? 'dnf upgrade kernel && reboot' : 'apt update && apt upgrade && reboot',
        KernelState.reboot => 'reboot',
        _ => '',
      };

  // 在交互式 bash 里执行：只能是一行，不能含感叹号
  static const _read = r"echo run=$(uname -r); echo build=$(uname -v); systemd-detect-virt -cq 2>/dev/null && echo box=1; "
      r"systemctl is-enabled -q qcc-gateway 2>/dev/null && echo gw=1; "
      r"if command -v dpkg-query >/dev/null; then echo kind=deb; "
      r"dpkg-query -W -f='have=${db:Status-Abbrev} ${Package} ${Version}\n' 'linux-image-*' 2>/dev/null | command grep '^have=ii'; "
      r"[ -e /run/reboot-required ] && echo boot=1; "
      r"echo at=$(stat -c %Y /var/lib/apt/periodic/update-success-stamp /var/lib/apt/lists 2>/dev/null | sort -n | tail -n1); "
      r"LC_ALL=C nice timeout 40 apt-get -s -q -o Debug::NoLocking=1 dist-upgrade </dev/null 2>/dev/null | command grep '^Inst linux-image-' | sed 's/^/new=/'; "
      r"elif command -v rpm >/dev/null; then echo kind=rpm; "
      r"rpm -q --qf 'have=ii kernel-%{VERSION}-%{RELEASE}.%{ARCH} -\n' kernel-core kernel 2>/dev/null | command grep '^have=ii'; "
      r"echo at=$(find /var/cache/dnf /var/cache/libdnf5 /var/cache/yum -name repomd.xml -printf '%T@\n' 2>/dev/null | cut -d. -f1 | sort -n | tail -n1); "
      r"LC_ALL=C nice timeout 40 $(command -v dnf || command -v yum) -q -C check-update kernel-core kernel </dev/null 2>/dev/null | command grep '^kernel' | sed 's/^/new=/'; "
      r"fi; true";
  static const _refresh = r"if command -v apt-get >/dev/null; then LC_ALL=C timeout 150 apt-get -qq -o DPkg::Lock::Timeout=30 update </dev/null; else LC_ALL=C timeout 150 $(command -v dnf || command -v yum) -q makecache </dev/null; fi";

  /// [refresh]：先让服务器更新软件源信息（只更新目录，不安装任何东西）。
  static Future<KernelInfo> check(GwConn c, {bool refresh = false}) async {
    if (refresh) {
      final (rc, out) = await runRoot(c, _refresh, timeout: const Duration(seconds: 200));
      if (rc != 0) throw GwError(GwError.io, tr('更新软件源没有成功：{0}', [out.length > 400 ? out.substring(out.length - 400) : out]));
    }
    final (_, out) = await runRoot(c, _read, timeout: const Duration(seconds: 90));
    return parse(out, DateTime.now());
  }

  static final _rel = RegExp(r'^(\d+(?:\.\d+)*(?:-\d+)*(?:[+~.][^-\s]*)?)(?:-(\S+))?$');

  /// 版本里的数字与类型：7.0.0-38-generic → [7,0,0,38], generic。不同类型（generic、aws、cloud）不能互相比较
  static (List<int>, String)? _split(String v) {
    final m = _rel.firstMatch(v);
    return m == null ? null : ([for (final d in RegExp(r'\d+').allMatches(m[1]!)) int.tryParse(d[0]!) ?? 0], m[2] ?? '');
  }

  /// a 比 b 新，并且类型相同
  static bool newer(String a, String b) {
    final x = _split(a), y = _split(b);
    if (x == null || y == null || x.$2 != y.$2) return false;
    for (var i = 0; i < x.$1.length || i < y.$1.length; i++) {
      final m = i < x.$1.length ? x.$1[i] : 0, n = i < y.$1.length ? y.$1[i] : 0;
      if (m != n) return m > n;
    }
    return false;
  }

  static KernelInfo parse(String out, DateTime now) {
    final one = <String, String>{}, have = <String, String>{}, fresh = <String, String>{}; // 版本 → 软件包版本 / 来源
    for (final l in out.replaceAll(RegExp(r'\x1b\[[0-9;]*[A-Za-z]'), '').split('\n')) {
      final i = l.indexOf('=');
      if (i < 1) continue;
      final k = l.substring(0, i), v = l.substring(i + 1).trim(), w = v.split(RegExp(r'\s+'));
      if (k == 'have' && w.length > 2) {
        final r = w[1].replaceFirst(RegExp(r'^(linux-image-(unsigned-)?|kernel-)'), '');
        if (_split(r) != null && !r.endsWith('-dbg')) have[r] = w[2];
      } else if (k == 'new' && w.length > 1) {
        final r = w[0] == 'Inst' ? w[1].replaceFirst(RegExp(r'^linux-image-(unsigned-)?'), '') : '${w[1].replaceFirst(RegExp(r'^\d+:'), '')}.${w[0].split('.').last}';
        if (_split(r) != null && !r.endsWith('-dbg')) fresh[r] = v;
      } else {
        one[k] = v;
      }
    }
    final run = one['run'] ?? '', kind = _split(run)?.$2;
    String top(Iterable<String> l) => l.where((x) => _split(x)?.$2 == kind).fold('', (a, b) => a.isEmpty || newer(b, a) ? b : a);
    final inst = top(have.keys), at = int.tryParse(one['at'] ?? '');
    // 旧内核自己的小更新不算；版本号相同时，软件包版本不同才算
    final avail = top(fresh.keys.where((x) => inst.isEmpty || newer(x, inst) || x == inst && !fresh[x]!.contains('(${have[x]} ')));
    final listed = at == null ? null : DateTime.fromMillisecondsSinceEpoch(at * 1000);
    // Debian 的小更新不改变 uname -r，只能比较编译版本
    final build = RegExp(r'Debian (\S+)').firstMatch(one['build'] ?? '')?[1];
    final rebuilt = build != null && have[run] != null && have[run] != build;
    final box = one['box'] == '1', kernelBoot = inst.isNotEmpty && newer(inst, run) || rebuilt;
    final state = box || kind == null
        ? KernelState.unknown
        : avail.isNotEmpty
            ? KernelState.update
            : kernelBoot || one['boot'] == '1'
                ? KernelState.reboot
                : !have.containsKey(run)
                    ? KernelState.unknown
                    : listed == null || now.difference(listed).inDays >= 7
                        ? KernelState.stale
                        : KernelState.ok;
    return KernelInfo._(state, run, inst, avail, (fresh[avail] ?? '').toLowerCase().contains('security'), !kernelBoot && one['boot'] == '1', box, one['gw'] == '1', one['kind'] == 'rpm', listed);
  }
}
