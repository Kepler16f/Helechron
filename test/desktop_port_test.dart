import 'dart:convert';
import 'dart:io';

import 'package:celechron/services/desktop_stream_proxy.dart';
import 'package:celechron/services/desktop_window_service.dart';
import 'package:celechron/services/zhiyun_service.dart';
import 'package:celechron/utils/platform_features.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DesktopWindowBounds persistence and clamping', () {
    test('falls back to default dimensions when null', () {
      final b = DesktopWindowBounds.fromJson(null);
      expect(b.width, DesktopWindowBounds.defaultWidth);
      expect(b.height, DesktopWindowBounds.defaultHeight);
      expect(b.x, isNull);
      expect(b.y, isNull);
      expect(b.isMaximized, isFalse);
    });

    test('round-trips valid window geometry including maximized flag', () {
      const original = DesktopWindowBounds(
        width: 1440,
        height: 900,
        x: 120,
        y: 80,
        isMaximized: true,
      );
      final restored = DesktopWindowBounds.fromJson(original.toJson());
      expect(restored.width, 1440);
      expect(restored.height, 900);
      expect(restored.x, 120);
      expect(restored.y, 80);
      expect(restored.isMaximized, isTrue);
    });

    test('clamps undersized dimensions and drops off-screen positions', () {
      final restored = DesktopWindowBounds.fromJson({
        'width': 100,
        'height': 120,
        'x': 99999,
        'y': -5000,
        'isMaximized': false,
      });
      expect(restored.width, DesktopWindowBounds.minWidth);
      expect(restored.height, DesktopWindowBounds.minHeight);
      expect(restored.x, isNull);
      expect(restored.y, isNull);
    });
  });

  group('PlatformFeatures desktop capability matrix', () {
    test('detects desktop capabilities consistently on desktop hosts', () {
      final runningOnDesktop =
          Platform.isWindows || Platform.isMacOS || Platform.isLinux;
      expect(PlatformFeatures.isDesktop, runningOnDesktop);
      expect(PlatformFeatures.hasSystemTray, runningOnDesktop);
      if (runningOnDesktop) {
        expect(PlatformFeatures.hasNotificationSupport, isTrue);
        expect(PlatformFeatures.hasBackgroundRefresh, isTrue);
        expect(PlatformFeatures.supportsSystemAccent, isTrue);
        expect(PlatformFeatures.hasInAppUpdateCheck, isTrue);
        expect(PlatformFeatures.hasSystemCalendarSync, isFalse);
        expect(PlatformFeatures.hasWidgetSupport, isFalse);
        expect(PlatformFeatures.usesFlutterPlugins, isFalse);
      }
    });
  });

  group('ZhiyunService replay signing and live CDN classification', () {
    test('classifies livepgc and live auth_key as self-signed, but not VOD replay', () {
      const vodUrl =
          'https://vod.cmc.zju.edu.cn/pdefault/2026/12/14/demo.mp4?auth_key=1797245021-0-0-abc';
      const livePgcUrl =
          'https://livepgc.cmc.zju.edu.cn/pgc/123.m3u8?auth_key=1797245021-0-0-abc';

      expect(
        ZhiyunService.isSelfSignedLiveCdnUrl(vodUrl, isLive: false),
        isFalse,
      );
      expect(
        ZhiyunService.isSelfSignedLiveCdnUrl(vodUrl, isLive: true),
        isTrue,
      );
      expect(
        ZhiyunService.isSelfSignedLiveCdnUrl(livePgcUrl, isLive: false),
        isTrue,
      );
      expect(
        ZhiyunService.isSelfSignedLiveCdnUrl(livePgcUrl, isLive: true),
        isTrue,
      );
    });

    test('signPlayUrl appends clientUUID while preserving auth_key on VOD replay', () {
      const vodUrl =
          'https://vod.cmc.zju.edu.cn/pdefault/2026/12/14/demo.mp4?auth_key=1797245021-0-0-abc';
      final signed = ZhiyunService.signPlayUrl(vodUrl, isLive: false);
      final uri = Uri.parse(signed);
      expect(uri.queryParameters['auth_key'], '1797245021-0-0-abc');
      expect(uri.queryParameters['clientUUID'], isNotEmpty);

      const livePgcUrl =
          'https://livepgc.cmc.zju.edu.cn/pgc/123.m3u8?auth_key=1797245021-0-0-abc';
      expect(
        ZhiyunService.signPlayUrl(livePgcUrl, isLive: true),
        livePgcUrl,
      );
    });
  });

  group('DesktopStreamProxy loopback direct streaming', () {
    test('forwards Range + custom headers and rewrites HLS m3u8 playlists', () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final receivedHeaders = <String, String>{};
      upstream.listen((req) async {
        receivedHeaders['referer'] = req.headers.value('referer') ?? '';
        receivedHeaders['range'] = req.headers.value('range') ?? '';
        if (req.uri.path == '/video.mp4') {
          const payload = '0123456789ABCDEF';
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-3/${payload.length}',
          );
          req.response.write(payload.substring(0, 4));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/live/index.m3u8') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/vnd.apple.mpegurl',
          );
          req.response.write(
            '#EXTM3U\n'
            '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
            'seg001.ts\n',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/live/seg001.ts') {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('TS_DATA');
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
      });

      final proxy = DesktopStreamProxy();
      final client = HttpClient();
      try {
        final mp4Local = await proxy.registerStream(
          'http://127.0.0.1:${upstream.port}/video.mp4',
          headers: const {'Referer': 'https://classroom.zju.edu.cn/'},
          resetExisting: true,
        );
        expect(mp4Local, endsWith('/video.mp4'));

        final mp4Req = await client.getUrl(Uri.parse(mp4Local));
        mp4Req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-3');
        final mp4Resp = await mp4Req.close();
        final mp4Body = await utf8.decodeStream(mp4Resp);
        expect(mp4Resp.statusCode, HttpStatus.partialContent);
        expect(mp4Body, '0123');
        expect(receivedHeaders['referer'], 'https://classroom.zju.edu.cn/');
        expect(receivedHeaders['range'], 'bytes=0-3');

        final hlsLocal = await proxy.registerStream(
          'http://127.0.0.1:${upstream.port}/live/index.m3u8',
          headers: const {'Referer': 'https://classroom.zju.edu.cn/'},
          resetExisting: true,
        );
        final hlsResp = await (await client.getUrl(Uri.parse(hlsLocal))).close();
        final manifest = await utf8.decodeStream(hlsResp);
        expect(hlsResp.statusCode, HttpStatus.ok);
        expect(manifest, contains('http://127.0.0.1:${proxy.port}/s/'));
        expect(manifest, contains('/segment.ts'));
        expect(manifest, contains('URI="http://127.0.0.1:${proxy.port}/s/'));

        final segLine = const LineSplitter()
            .convert(manifest)
            .firstWhere((l) => l.startsWith('http://127.0.0.1:'));
        final segResp = await (await client.getUrl(Uri.parse(segLine))).close();
        expect(await utf8.decodeStream(segResp), 'TS_DATA');

        final errLocal = await proxy.registerStream(
          'http://127.0.0.1:${upstream.port}/denied.mp4',
          headers: const {},
          resetExisting: true,
        );
        final errResp = await (await client.getUrl(Uri.parse(errLocal))).close();
        await errResp.drain<void>();
        expect(errResp.statusCode, HttpStatus.forbidden);
        expect(proxy.lastError, contains('403'));
      } finally {
        client.close(force: true);
        await proxy.dispose();
        await upstream.close(force: true);
      }
    });
  });
}
