import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../i18n/text.dart';
import 'conn.dart';
import 'qssl.dart';

/// 本机入口：在 127.0.0.1 上开一个端口，把每条连接经 QCC-SSL 送到网关的一个转发目标。
/// 普通浏览器不支持 QCC-SSL，用它就能直接访问：浏览器 → 本机端口 → QCC-SSL（公网）→ 网关 → 应用。
/// 只监听 127.0.0.1；但本机的其他程序也能使用它，不用时应关闭。
class LocalBridge {
  final String host, nodeId, target;
  final int gatewayPort;
  final bool http;
  final GwIdentity? me;
  final Relay? relay;
  final ServerSocket _srv;
  GwSession? _s;
  Future<GwSession>? _opening;
  bool closed = false;
  int connections = 0, bytes = 0;

  LocalBridge._(this._srv, this.host, this.gatewayPort, this.nodeId, this.target, this.http, this.me, this.relay) {
    _srv.listen(_serve, onError: (_) {});
  }

  int get port => _srv.port;
  String get address => http ? 'http://127.0.0.1:$port/' : '127.0.0.1:$port';

  /// [me] = null 为匿名，只能访问公开目标。连接失败抛 [GwError]。
  static Future<LocalBridge> open({required String host, required int gatewayPort, required String nodeId, required String target, required bool http, GwIdentity? me, Relay? relay, int localPort = 0}) async {
    final s = await GwSession.login(host, gatewayPort, nodeId, me, relay: relay);
    final ServerSocket srv;
    try {
      srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, localPort);
    } on SocketException catch (e) {
      s.conn.close();
      throw GwError(GwError.io, tr('本机端口打不开：{0}', [e.osError?.message ?? e.message]));
    }
    return LocalBridge._(srv, host, gatewayPort, nodeId, target, http, me, relay).._s = s;
  }

  /// 断线后自动重连。需要证书的目标靠会话恢复，不再需要私钥；恢复不了就停止。
  Future<GwSession> _session() async {
    final s = _s;
    if (s != null && !s.conn.isClosed) return s;
    return _opening ??= () async {
      try {
        if (s != null && s.canResume) {
          try {
            return _s = await s.resume(null, null, relay);
          } on GwError catch (_) {
            if (me != null) rethrow;
          }
        }
        if (me != null) throw GwError(GwError.sessionExpired, tr('会话已结束，请重新打开'));
        return _s = await GwSession.login(host, gatewayPort, nodeId, null);
      } finally {
        _opening = null;
      }
    }();
  }

  /// 别的网页也能让浏览器访问 127.0.0.1。只接受直接打开本机地址、或本页面自己发出的请求。
  String? _reject(String head) {
    String? h(String n) => RegExp('^$n:[ \\t]*(.*?)[ \\t]*\$', multiLine: true, caseSensitive: false).firstMatch(head)?.group(1);
    final self = {'127.0.0.1:$port', 'localhost:$port'}, origin = h('origin');
    if (!self.contains(h('host')?.toLowerCase())) return tr('请使用本机地址打开');
    if (origin != null && !self.any((x) => origin == 'http://$x')) return tr('拒绝来自其他网页的请求');
    if (h('sec-fetch-site') == 'cross-site' && h('sec-fetch-mode') != 'navigate') return tr('拒绝来自其他网页的请求');
    return null;
  }

  Future<void> _serve(Socket c) async {
    connections++;
    c.done.ignore();
    final it = StreamIterator<Uint8List>(c);
    GwStream? s;
    try {
      c.setOption(SocketOption.tcpNoDelay, true);
      final first = BytesBuilder();
      if (http) {
        // 网站：网关每条流处理一个请求，浏览器会为每个请求新开连接
        while (!String.fromCharCodes(first.toBytes()).contains('\r\n\r\n')) {
          if (first.length > 65536 || !await it.moveNext()) return c.destroy();
          first.add(it.current);
        }
        final no = _reject(String.fromCharCodes(first.toBytes()).split('\r\n\r\n').first.replaceAll('\r\n', '\n'));
        if (no != null) return await _page(c, '403 Forbidden', no);
      }
      s = await (await _session()).conn.open({'kind': http ? 'http' : 'tcp', 'target': target});
      final st = s;
      unawaited(() async {
        try {
          if (first.isNotEmpty) await st.write(first.takeBytes());
          while (await it.moveNext()) {
            bytes += it.current.length;
            await st.write(it.current);
          }
          st.eof();
        } catch (_) {
          st.reset();
        }
      }());
      for (Uint8List? d; (d = await st.read()) != null;) {
        bytes += d!.length;
        c.add(d);
        await c.flush();
      }
      await c.close();
      c.destroy();
    } catch (e) {
      s?.reset();
      if (http && s == null) await _page(c, '502 Bad Gateway', tr('无法经 QCC-SSL 连接：{0}', [e]));
      c.destroy();
    }
  }

  static Future<void> _page(Socket c, String status, String text) async {
    try {
      c.write('HTTP/1.1 $status\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n<!doctype html><meta charset="utf-8"><p>${text.replaceAll(RegExp('[<>&]'), ' ')}</p>');
      await c.flush();
      await c.close();
    } catch (_) {}
    c.destroy();
  }

  Future<void> close() async {
    closed = true;
    await _srv.close();
    _s?.conn.close();
  }
}
