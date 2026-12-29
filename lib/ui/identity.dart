import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:qcc_core/qcc_core.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../i18n/i18n.dart';
import '../model/store.dart';
import '../model/vault.dart';
import 'cert_list.dart';
import 'dialogs.dart';

String get noFileAccess => tr('保存窗口没有打开：应用缺少文件访问权限。请检查 macos/Runner 下两个 .entitlements 里的 files.user-selected.read-write，然后完全退出并重新编译。');

/// 新建或恢复一张证书，返回它的地址；取消返回 null。
Future<String?> createCert(BuildContext context, Vault vault) => Navigator.of(context).push(MaterialPageRoute<String>(builder: (_) => IdentityPage(vault)));

/// 选择登录证书。一张都没有时直接进入新建或恢复。
Future<String?> pickCert(BuildContext context, Vault vault, AppStore store, String title, {String? current}) async {
  if (vault.certs.isEmpty) return createCert(context, vault);
  final r = await showDialog<String>(
      context: context,
      builder: (c) {
        final size = MediaQuery.sizeOf(c), w = min(1020.0, size.width - 130);
        return AlertDialog(
            title: Text(title),
            content: SizedBox(
                width: w,
                height: CertList.heightFor(vault.certs.length, w, size.height - 260),
                child: CertList(vault: vault, store: store, current: current, autofocus: true, onPick: (x) => Navigator.pop(c, x.address))),
            actions: [
              Tooltip(message: tr('每台服务器单独一张，一张泄露不影响其他服务器'), child: OutlinedButton.icon(onPressed: () => Navigator.pop(c, ''), icon: const Icon(Icons.add, size: 18), label: Text(tr('新建或恢复证书…')))),
              TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('取消'))),
            ]);
      });
  return r == '' && context.mounted ? createCert(context, vault) : r;
}

/// 公钥文件内容。最早版本的证书没有记录公钥，需要输入一次密码。
Future<String?> publicKeyOf(BuildContext context, Vault vault, String cert) async {
  if (vault.publicKeyFile(cert) == null) (await askUnlock(context, vault, cert, tr('取得公钥')))?.wipe();
  return vault.publicKeyFile(cert);
}

/// 导出公钥文件，用于手工放到服务器，或交给别人授权。
Future<void> exportPublicKey(BuildContext context, Vault vault, String cert) async {
  final text = await publicKeyOf(context, vault, cert);
  if (text == null || !context.mounted) return;
  try {
    final to = await getSaveLocation(suggestedName: QccAddress.fileName(vault.of(cert)!.fileName, cert, ext: 'dsapublic'));
    if (to == null) return;
    await File(to.path).writeAsString(text, flush: true);
    if (context.mounted) toast(context, tr('公钥文件已保存。上传到服务器后执行：qccgw add 文件名'));
  } catch (e) {
    if (context.mounted) toast(context, tr('保存失败：{0}', [e]));
  }
}

/// 新建登录证书（密钥对），或用登录文件 / 二维码恢复。
///   新建：设置登录密码 → 设置文件密码 → 保存加密的登录文件或二维码 → 完成。保存过备份才会创建。
///   恢复：选择文件或二维码图片 → 登录密码 → 文件密码。
/// 种子只在程序内部使用，界面从不显示。
class IdentityPage extends StatelessWidget {
  final Vault vault;
  const IdentityPage(this.vault, {super.key});

  /// 先确认钥匙串可用，免得做到最后一步才失败。
  Future<bool> _ready(BuildContext context) async {
    try {
      await vault.check();
      return true;
    } catch (e) {
      if (context.mounted) await confirm(context, tr('系统钥匙串不可用'), tr('请检查 macos/Runner 下两个 .entitlements 里的 keychain-access-groups，并在 Xcode 选择开发团队，然后重新编译。\n\n{0}', [e]), action: tr('知道了'));
      return false;
    }
  }

  Future<void> _create(BuildContext context) async {
    if (!await _ready(context) || !context.mounted) return;
    final pass = await QccDialogs.loginPassword(context, setMode: true, hint: tr('{0}。它能登录使用这张证书的服务器，建议 12 位以上。密码不保存在任何地方，忘记后无法找回。', [QccPassword.loginRuleText]));
    if (pass == null || !context.mounted) return;
    var mnemonic = QccKeys.generateMnemonic();
    try {
      final (address, pub) = await QccDialogs.progress(context, tr('正在生成密钥…'), () => _derive(mnemonic, pass));
      while (context.mounted) {
        final r = await _backup(context, mnemonic: mnemonic, address: address, password: pass);
        if (r != null) {
          await vault.save(mnemonic: mnemonic, address: address, publicKeyHex: pub, nick: r);
          if (context.mounted) Navigator.pop(context, address);
          return;
        }
        if (!context.mounted) return;
        if (!await confirm(context, tr('还没有保存备份'), tr('没有备份，这台电脑损坏或重装后就无法再登录服务器。保存后才会创建证书。'), action: tr('继续备份'))) return;
      }
    } catch (e) {
      if (context.mounted) toast(context, tr('创建失败：{0}', [e]));
    } finally {
      mnemonic = '';
    }
  }

  static Future<(String, String)> _derive(String m, String p) async {
    final k = await QccKeys.fromMnemonic(m, p);
    k.wipe();
    return (k.address, k.publicKeyHex);
  }

  Future<void> _restore(BuildContext context) async {
    if (!await _ready(context) || !context.mounted) return;
    final t = Stopwatch()..start();
    final f = await openFile(acceptedTypeGroups: [XTypeGroup(label: tr('登录文件或二维码图片'))], confirmButtonText: tr('恢复'));
    if (f == null) {
      if (t.elapsedMilliseconds < 400 && context.mounted) toast(context, noFileAccess.replaceFirst(tr('保存'), tr('选择文件')));
      return;
    }
    final raw = await QccBackupReader.fromBytes(await f.readAsBytes(), path: f.path);
    if (!context.mounted) return;
    if (raw == null) return toast(context, tr('没有找到备份内容。请选择 .qccbak 登录文件，或清晰完整的二维码图片'));
    var pub = '';
    final r = await QccDialogs.importBackup(context, raw, derive: (m, p) async {
      final (a, k) = await _derive(m, p);
      pub = k;
      return a;
    });
    if (r == null) return; // 取消或失败，已提示
    try {
      await vault.save(mnemonic: r.backup.mnemonic, address: r.address, publicKeyHex: pub, nick: r.backup.nick);
      if (context.mounted) Navigator.pop(context, r.address);
    } catch (e) {
      if (context.mounted) toast(context, tr('保存失败：{0}', [e]));
    } finally {
      r.backup.wipe();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    Widget card(IconData i, String title, String text, VoidCallback f) => Expanded(
        child: Card(
            clipBehavior: Clip.antiAlias,
            child: InkWell(
                onTap: f,
                child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Icon(i, size: 30, color: Theme.of(context).colorScheme.primary),
                      const SizedBox(height: 12),
                      Text(title, style: t.titleMedium),
                      const SizedBox(height: 6),
                      Text(text, style: t.bodySmall),
                    ])))));
    return Scaffold(
        appBar: AppBar(),
        body: Center(
            child: SizedBox(
                width: 600,
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(tr('登录证书'), style: t.headlineSmall),
                  const SizedBox(height: 8),
                  Text(tr('可以多台服务器共用一张，也可以每台单独一张。不要与存放资产的钱包共用。')),
                  const SizedBox(height: 20),
                  IntrinsicHeight(
                      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    card(Icons.add_moderator_outlined, tr('新建证书'), tr('设置密码，然后把加密的登录文件或二维码保存到 U 盘等安全的地方。'), () => _create(context)),
                    const SizedBox(width: 16),
                    card(Icons.settings_backup_restore, tr('恢复证书'), tr('选择登录文件或二维码图片，输入登录密码和文件密码。'), () => _restore(context)),
                  ])),
                ]))));
  }
}

/// 设置里再次导出：先用登录密码解锁。
Future<void> exportLoginFile(BuildContext context, Vault vault, String cert) async {
  final pass = await QccDialogs.loginPassword(context, hint: tr('导出前确认是你本人'));
  if (pass == null || !context.mounted) return;
  try {
    final k = await QccDialogs.progress(context, tr('正在核对密码…'), () => vault.unlock(cert, pass));
    if (!context.mounted) return k?.wipe();
    if (k == null) return toast(context, tr('密码不正确'));
    try {
      await _backup(context, mnemonic: k.mnemonic, address: k.address, password: pass, nick: vault.of(cert)?.nick ?? '');
    } finally {
      k.wipe();
    }
  } catch (e) {
    if (context.mounted) toast(context, tr('导出失败：{0}', [e]));
  }
}

/// 设置文件密码并保存备份。至少保存过一份时返回昵称，否则返回 null。
Future<String?> _backup(BuildContext context, {required String mnemonic, required String address, required String password, String nick = ''}) async {
  final r = await QccDialogs.exportBackup(context, mnemonic: mnemonic, address: address, loginPassword: password, nick: nick, app: 'qcc_term');
  if (r == null || !context.mounted) return null;
  final saved = await showDialog<bool>(context: context, barrierDismissible: false, builder: (_) => _BackupDialog(r.data, r.fileName));
  return saved == true ? QccTransfer.peek(r.data)?.nick ?? '' : null;
}

class _BackupDialog extends StatefulWidget {
  final String data, fileName;
  const _BackupDialog(this.data, this.fileName);
  @override
  State<_BackupDialog> createState() => _BackupDialogState();
}

class _BackupDialogState extends State<_BackupDialog> {
  final List<String> _saved = [];
  String? _err; // 显示在对话框里：SnackBar 会被对话框挡住
  bool _busy = false;

  Future<void> _save(String name, Future<Uint8List> Function() bytes) async {
    if (_busy) return;
    setState(() => (_busy = true, _err = null));
    String? err;
    try {
      final t = Stopwatch()..start();
      final to = await getSaveLocation(suggestedName: name);
      if (to == null) {
        // 人不可能这么快点“取消”：窗口根本没有弹出来
        if (t.elapsedMilliseconds < 400) err = noFileAccess;
      } else {
        final f = File(to.path);
        await f.writeAsBytes(await bytes(), flush: true);
        // 重新读取并识别一遍，确认这份备份能用来恢复
        if (await QccBackupReader.fromBytes(await f.readAsBytes(), path: to.path) != widget.data) {
          err = name.endsWith('.png') ? tr('二维码图片没能通过自动核对，请改用“保存文件”') : tr('写入后读回的内容不一致，请换一个位置重试');
        } else {
          _saved.add(to.path);
        }
      }
    } catch (e) {
      err = tr('保存失败：{0}', [e]);
    }
    if (mounted) setState(() => (_busy = false, _err = err));
  }

  /// 白底、留白边的 PNG（留白不足会影响识别）。
  Future<Uint8List> _png() async {
    const size = 1200.0, margin = 80.0;
    final qr = await QrPainter(data: widget.data, version: QrVersions.auto, gapless: true,
            eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: Colors.black),
            dataModuleStyle: const QrDataModuleStyle(dataModuleShape: QrDataModuleShape.square, color: Colors.black))
        .toImage(size);
    final rec = ui.PictureRecorder();
    Canvas(rec)
      ..drawRect(const Rect.fromLTWH(0, 0, size + 2 * margin, size + 2 * margin), Paint()..color = Colors.white)
      ..drawImage(qr, const Offset(margin, margin), Paint());
    final img = await rec.endRecording().toImage((size + 2 * margin).toInt(), (size + 2 * margin).toInt());
    return (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(tr('保存登录文件')),
        content: SizedBox(
            width: 420,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(tr('文件和二维码内容相同，已加密，保存任意一种即可。建议再存一份到 U 盘。恢复时需要登录密码和文件密码。')),
              const SizedBox(height: 16),
              Container(color: Colors.white, padding: const EdgeInsets.all(12), child: QrImageView(data: widget.data, version: QrVersions.auto, size: 260, gapless: true)),
              const SizedBox(height: 16),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                FilledButton.icon(onPressed: _busy ? null : () => _save(widget.fileName, () async => Uint8List.fromList(widget.data.codeUnits)), icon: const Icon(Icons.save_alt, size: 18), label: Text(tr('保存文件'))),
                const SizedBox(width: 12),
                OutlinedButton.icon(onPressed: _busy ? null : () => _save(widget.fileName.replaceAll(RegExp(r'\.qccbak$'), '.png'), _png), icon: const Icon(Icons.qr_code_2, size: 18), label: Text(tr('保存二维码图片'))),
              ]),
              if (_err != null) Padding(padding: const EdgeInsets.only(top: 12), child: SelectableText(_err!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
              for (final p in _saved) Padding(padding: const EdgeInsets.only(top: 8), child: Text(tr('✓ 已保存并核对：{0}', [p]), style: Theme.of(context).textTheme.bodySmall)),
            ])),
        actions: [
          if (_saved.isEmpty) TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('取消'))),
          FilledButton(onPressed: _saved.isEmpty ? null : () => Navigator.pop(context, true), child: Text(tr('完成'))),
        ],
      );
}
