import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'package:celechron/http/zjuServices/network_defense.dart';

class _ProxiedTarget {
  _ProxiedTarget({
    required this.uri,
    required this.headers,
  });

  final Uri uri;
  final Map<String, String> headers;
}

/// 桌面端流媒体本地回环代理（`127.0.0.1:<ephemeralPort>`）。
///
/// 作用：
/// 1. 令 `media_kit` (`libmpv` / `libcurl`) 的所有 HTTP/HTTPS 音视频请求统一经由 Dart
///    `HttpClient` + [applyZjuNetworkDefense] 发起，严格遵守「校内服务强制直连」与
///    「全局直连」开关及证书容错，彻底绕过系统代理 / VPN 劫持。
/// 2. 透传 `Range` / `If-Range` / `HEAD` 请求与 `206 Partial Content` 响应，支持 MP4 毫秒级拖拽。
/// 3. 自动改写 HLS `.m3u8` 清单中的子列表与分片地址，使直播分片同样走强制直连与鉴权头。
class DesktopStreamProxy {
  HttpServer? _server;
  HttpClient? _client;
  final Map<String, _ProxiedTarget> _targets = {};
  final Map<String, String> _uriToId = {};
  int _nextId = 0;

  String? _lastError;
  String? get lastError => _lastError;

  bool get isRunning => _server != null;
  int? get port => _server?.port;

  Future<void> ensureStarted() async {
    if (_server != null) return;
    final client = HttpClient();
    applyZjuNetworkDefense(
      client,
      connectionTimeout: const Duration(seconds: 12),
    );
    client.autoUncompress = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _client = client;
    _server = server;
    unawaited(
      server.forEach(_handleRequest).catchError((Object e) {
        debugPrint('[DesktopStreamProxy] server loop error: $e');
      }),
    );
  }

  /// 注册远端音视频流，返回可供 libmpv 直接播放的本地 `http://127.0.0.1:<port>/s/<id>/<ext>` 地址。
  Future<String> registerStream(
    String upstreamUrl, {
    required Map<String, String> headers,
    bool resetExisting = false,
  }) async {
    await ensureStarted();
    _lastError = null;
    if (resetExisting) {
      _targets.clear();
      _uriToId.clear();
    }
    final uri = Uri.parse(upstreamUrl);
    return _registerUri(uri, headers);
  }

  String _registerUri(Uri uri, Map<String, String> headers) {
    final key = uri.toString();
    final existingId = _uriToId[key];
    final id = existingId ?? (++_nextId).toString();
    _uriToId[key] = id;
    _targets[id] = _ProxiedTarget(
      uri: uri,
      headers: Map<String, String>.from(headers),
    );
    final fileName = _inferSafeFileName(uri);
    return 'http://127.0.0.1:${_server!.port}/s/$id/$fileName';
  }

  String _inferSafeFileName(Uri uri) {
    final path = uri.path.toLowerCase();
    if (path.endsWith('.m3u8')) return 'index.m3u8';
    if (path.endsWith('.mp4')) return 'video.mp4';
    if (path.endsWith('.flv')) return 'stream.flv';
    if (path.endsWith('.ts')) return 'segment.ts';
    if (path.endsWith('.m4s')) return 'segment.m4s';
    if (path.endsWith('.aac')) return 'audio.aac';
    return 'stream.bin';
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final res = req.response;
    try {
      if (req.method != 'GET' && req.method != 'HEAD') {
        res.statusCode = HttpStatus.methodNotAllowed;
        await res.close();
        return;
      }

      final segments = req.uri.pathSegments;
      if (segments.length < 2 || segments[0] != 's') {
        res.statusCode = HttpStatus.notFound;
        await res.close();
        return;
      }

      final id = segments[1];
      final target = _targets[id];
      final client = _client;
      if (target == null || client == null) {
        res.statusCode = HttpStatus.notFound;
        await res.close();
        return;
      }

      final upstreamResp = await _openUpstreamFollowingRedirects(
        client: client,
        method: req.method,
        initialUri: target.uri,
        targetHeaders: target.headers,
        incomingRequest: req,
      );

      final finalUri = upstreamResp.$1;
      final resp = upstreamResp.$2;

      if (resp.statusCode >= 400) {
        _lastError = '上游返回 HTTP ${resp.statusCode} (${finalUri.host})';
      }

      final contentType = resp.headers.contentType?.mimeType.toLowerCase() ?? '';
      final isHlsManifest =
          req.method == 'GET' &&
          resp.statusCode >= 200 &&
          resp.statusCode < 300 &&
          (finalUri.path.toLowerCase().endsWith('.m3u8') ||
              contentType.contains('mpegurl'));

      if (isHlsManifest) {
        final rawBytes = await _readResponseBytes(resp);
        final text = utf8.decode(rawBytes, allowMalformed: true);
        final rewritten = _rewriteM3u8(
          manifest: text,
          baseUri: finalUri,
          headers: target.headers,
        );
        final outBytes = utf8.encode(rewritten);
        res.statusCode = resp.statusCode;
        res.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/vnd.apple.mpegurl; charset=utf-8',
        );
        res.headers.contentLength = outBytes.length;
        res.add(outBytes);
        await res.close();
        return;
      }

      res.statusCode = resp.statusCode;
      for (final headerName in const [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.etagHeader,
        HttpHeaders.lastModifiedHeader,
        HttpHeaders.cacheControlHeader,
      ]) {
        final val = resp.headers.value(headerName);
        if (val != null && val.isNotEmpty) {
          res.headers.set(headerName, val);
        }
      }
      if (resp.contentLength >= 0) {
        res.headers.contentLength = resp.contentLength;
      }

      if (req.method == 'HEAD') {
        await resp.drain<void>();
        await res.close();
        return;
      }

      try {
        await res.addStream(resp);
      } on SocketException {
        // libmpv 在探测/拖拽时会主动断开旧 Range 连接，属于正常行为
      } on HttpException {
        // 客户端提前关闭连接
      } finally {
        try {
          await res.close();
        } catch (_) {}
      }
    } catch (e) {
      _lastError = '直连代理异常: $e';
      try {
        res.statusCode = HttpStatus.badGateway;
        await res.close();
      } catch (_) {}
    }
  }

  Future<(Uri, HttpClientResponse)> _openUpstreamFollowingRedirects({
    required HttpClient client,
    required String method,
    required Uri initialUri,
    required Map<String, String> targetHeaders,
    required HttpRequest incomingRequest,
  }) async {
    var currentUri = initialUri;
    for (var hop = 0; hop < 6; hop++) {
      final upstreamReq = await client.openUrl(method, currentUri);
      upstreamReq.followRedirects = false;
      targetHeaders.forEach((k, v) {
        if (v.isNotEmpty) {
          upstreamReq.headers.set(k, v);
        }
      });
      final range = incomingRequest.headers.value(HttpHeaders.rangeHeader);
      if (range != null && range.isNotEmpty) {
        upstreamReq.headers.set(HttpHeaders.rangeHeader, range);
      }
      final ifRange = incomingRequest.headers.value(HttpHeaders.ifRangeHeader);
      if (ifRange != null && ifRange.isNotEmpty) {
        upstreamReq.headers.set(HttpHeaders.ifRangeHeader, ifRange);
      }
      final accept = incomingRequest.headers.value(HttpHeaders.acceptHeader);
      if (accept != null && accept.isNotEmpty) {
        upstreamReq.headers.set(HttpHeaders.acceptHeader, accept);
      }
      upstreamReq.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');

      final resp = await upstreamReq.close().timeout(
        const Duration(seconds: 15),
      );

      final location = resp.headers.value(HttpHeaders.locationHeader);
      if (resp.isRedirect && location != null && location.isNotEmpty) {
        await resp.drain<void>();
        currentUri = currentUri.resolve(location);
        continue;
      }
      return (currentUri, resp);
    }
    throw const HttpException('Too many redirects');
  }

  Future<List<int>> _readResponseBytes(HttpClientResponse resp) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  String _rewriteM3u8({
    required String manifest,
    required Uri baseUri,
    required Map<String, String> headers,
  }) {
    final uriAttrRegex = RegExp(r'URI="([^"]+)"');
    final lines = const LineSplitter().convert(manifest);
    final out = StringBuffer();
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        out.writeln(line);
        continue;
      }
      if (trimmed.startsWith('#')) {
        if (trimmed.contains('URI="')) {
          final replaced = line.replaceAllMapped(uriAttrRegex, (m) {
            final rawRef = m.group(1) ?? '';
            if (rawRef.isEmpty) return m.group(0)!;
            try {
              final resolved = baseUri.resolve(rawRef);
              if (resolved.scheme == 'http' || resolved.scheme == 'https') {
                final proxied = _registerUri(resolved, headers);
                return 'URI="$proxied"';
              }
            } catch (_) {}
            return m.group(0)!;
          });
          out.writeln(replaced);
        } else {
          out.writeln(line);
        }
        continue;
      }
      try {
        final resolved = baseUri.resolve(trimmed);
        if (resolved.scheme == 'http' || resolved.scheme == 'https') {
          out.writeln(_registerUri(resolved, headers));
          continue;
        }
      } catch (_) {}
      out.writeln(line);
    }
    return out.toString();
  }

  Future<void> dispose() async {
    _targets.clear();
    _uriToId.clear();
    final srv = _server;
    _server = null;
    final cli = _client;
    _client = null;
    try {
      await srv?.close(force: true);
    } catch (_) {}
    try {
      cli?.close(force: true);
    } catch (_) {}
  }
}
