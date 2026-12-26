import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Theme;
import 'package:flutter_miuix/miuix.dart' show MiuixTheme;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/theme/ael_theme_config.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/http/zjuServices/courses.dart';
import 'package:celechron/model/task.dart';
import 'package:celechron/model/todo.dart';
import 'package:celechron/page/task/homework_submission_page.dart';
import 'package:celechron/services/shared_homework_service.dart';

class _LoopbackRewriteHttpOverrides extends HttpOverrides {
  final int targetPort;
  _LoopbackRewriteHttpOverrides(this.targetPort);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final inner = super.createHttpClient(context);
    return _RewritingHttpClient(inner, targetPort);
  }
}

class _RewritingHttpClient implements HttpClient {
  final HttpClient _inner;
  final int _port;

  _RewritingHttpClient(this._inner, this._port);

  Uri _rewrite(Uri uri) {
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _port,
      path: uri.path.isEmpty ? '/' : uri.path,
      queryParameters: <String, String>{
        ...uri.queryParameters,
        '__orig_host': uri.host,
        '__orig_port': '${uri.port}',
      },
    );
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewrite(url));

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);

  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('DELETE', url);

  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('HEAD', url);

  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('PATCH', url);

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) => _inner.badCertificateCallback = callback;

  @override
  set connectionTimeout(Duration? timeout) =>
      _inner.connectionTimeout = timeout;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set idleTimeout(Duration timeout) => _inner.idleTimeout = timeout;

  @override
  Duration get idleTimeout => _inner.idleTimeout;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  bool get autoUncompress => _inner.autoUncompress;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  String? get userAgent => _inner.userAgent;

  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;

  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrapTestApp(Widget child) {
  final bundle = AelThemeEngine.resolve(
    brightness: Brightness.dark,
    source: ThemeColorSource.defaultBlue,
    customSeed: AelPalettePresets.defaultBlue,
    paletteStyle: ThemePaletteStyle.tonalSpot,
    contrastLevel: ThemeContrastLevel.standard,
  );
  return CupertinoApp(
    theme: bundle.cupertinoTheme,
    builder: (context, inner) => CupertinoTheme(
      data: bundle.cupertinoTheme,
      child: MiuixTheme(
        data: bundle.miuixTheme,
        child: Theme(data: bundle.materialTheme, child: inner!),
      ),
    ),
    home: child,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    Get.reset();
  });

  group('TronClass 两阶段磁盘流式直传与云对象存储协议测试', () {
    test(
      'uploadSubmissionFile 对 :8443 上传服务优先发送 Multipart PUT 并从磁盘分块流式直传大文件',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'tron_upload_test_',
        );
        final pdfFile = File('${tempDir.path}/微积分作业14.pdf');
        // 构造 1.2 MB 模拟 PDF 数据（跨越多个 64KB 读取块与 256KB flush 阈值）
        final expectedBytes = Uint8List(1200 * 1024);
        for (var i = 0; i < expectedBytes.length; i++) {
          expectedBytes[i] = (i * 31 + 7) & 0xFF;
        }
        await pdfFile.writeAsBytes(expectedBytes, flush: true);

        var rawPutCount = 0;
        var multipartPutCount = 0;
        Map<String, dynamic>? capturedTicketPayload;
        int capturedMultipartBodyLength = 0;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((HttpRequest req) async {
          if (req.method == 'POST' && req.uri.path == '/api/uploads') {
            final bodyStr = await utf8.decoder.bind(req).join();
            capturedTicketPayload = jsonDecode(bodyStr) as Map<String, dynamic>;
            req.response.statusCode = HttpStatus.created;
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'id': 23683375,
                'name': '微积分作业14.pdf',
                'status': 'ready',
                'upload_url':
                    'https://courses.zju.edu.cn:8443/upload/file/23683375?timestamp=1798282630&token=abc',
              }),
            );
            await req.response.close();
            return;
          }

          if (req.uri.path == '/upload/file/23683375') {
            final ct = req.headers.contentType?.toString() ?? '';
            if (req.method == 'PUT' && !ct.contains('multipart/form-data')) {
              rawPutCount++;
              await req.drain<void>();
              req.response.statusCode = HttpStatus.forbidden;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                '{"status":"ERROR","error":"no boundary defined in Content-Type"}',
              );
              await req.response.close();
              return;
            }
            if (req.method == 'PUT' && ct.contains('multipart/form-data')) {
              multipartPutCount++;
              final received = BytesBuilder(copy: false);
              await for (final chunk in req) {
                received.add(chunk);
              }
              final fullBody = received.takeBytes();
              capturedMultipartBodyLength = fullBody.length;
              // 校验头部包含 filename="微积分作业14.pdf" 且包含完整原始二进制长度
              final headPreview = utf8.decode(
                fullBody.sublist(0, 260),
                allowMalformed: true,
              );
              expect(headPreview, contains('name="file"'));
              expect(headPreview, contains('filename="微积分作业14.pdf"'));

              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                '{"file_key":"e028ed3feb16b62c25d6ec4c0a58b22c6cc064dd"}',
              );
              await req.response.close();
              return;
            }
          }

          await req.drain<void>();
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = _LoopbackRewriteHttpOverrides(server.port);
        final client = HttpClient();
        final progressEvents = <int>[];

        try {
          final uploadId = await Courses.uploadSubmissionFile(
            client,
            fileName: '微积分作业14.pdf',
            filePath: pdfFile.path,
            sessionCookie: Cookie('session', 'valid_session_token'),
            onProgress: (sent, total) {
              expect(total, equals(expectedBytes.length));
              if (progressEvents.isNotEmpty) {
                expect(sent, greaterThanOrEqualTo(progressEvents.last));
              }
              progressEvents.add(sent);
            },
          );

          expect(uploadId, equals(23683375));
          expect(rawPutCount, equals(0));
          expect(multipartPutCount, equals(1));
          expect(capturedTicketPayload?['name'], equals('微积分作业14.pdf'));
          expect(capturedTicketPayload?['size'], equals(expectedBytes.length));
          expect(
            capturedTicketPayload?['parent_type'],
            equals('submission_upload'),
          );
          expect(capturedTicketPayload?['is_scorm'], isFalse);
          expect(
            capturedMultipartBodyLength,
            greaterThan(expectedBytes.length),
          );
          expect(progressEvents, isNotEmpty);
          expect(progressEvents.last, equals(expectedBytes.length));
        } finally {
          client.close(force: true);
          HttpOverrides.global = prevOverrides;
          await server.close(force: true);
          await tempDir.delete(recursive: true);
        }
      },
    );

    test('外部云厂商预签名 OSS URL 使用无 Cookie 原始二进制 PUT', () async {
      var ossRawPutReceived = false;
      var ossHadCookie = false;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        if (req.method == 'POST' && req.uri.path == '/api/uploads') {
          await req.drain<void>();
          req.response.statusCode = HttpStatus.created;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'id': 99001,
              'upload_url':
                  'https://zju-tron.oss-cn-hangzhou.aliyuncs.com/object/99001.pdf?OSSAccessKeyId=ak&Signature=sig',
            }),
          );
          await req.response.close();
          return;
        }
        if (req.method == 'PUT' && req.uri.path == '/object/99001.pdf') {
          ossRawPutReceived = true;
          ossHadCookie = req.cookies.isNotEmpty;
          final body = await req.fold<List<int>>(
            <int>[],
            (acc, chunk) => acc..addAll(chunk),
          );
          expect(body, equals([1, 2, 3, 4, 5]));
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }
        await req.drain<void>();
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
      });

      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = _LoopbackRewriteHttpOverrides(server.port);
      final client = HttpClient();
      try {
        final id = await Courses.uploadSubmissionFile(
          client,
          fileName: 'report.pdf',
          fileBytes: const [1, 2, 3, 4, 5],
          sessionCookie: Cookie('session', 'secret_zju_cookie'),
        );
        expect(id, equals(99001));
        expect(ossRawPutReceived, isTrue);
        expect(ossHadCookie, isFalse);
      } finally {
        client.close(force: true);
        HttpOverrides.global = prevOverrides;
        await server.close(force: true);
      }
    });
  });

  group('系统分享选作业候选聚合与自动挂附件确认交互测试', () {
    test('SharedHomeworkService.buildCandidates 过滤小测并按待交优先与截止远近排序', () {
      final now = DateTime(2026, 12, 26, 18, 30);
      final todos = <Todo>[
        Todo.fromJson({
          'id': '101',
          'title': '第十五次作业',
          'course_name': '微积分（甲）Ⅰ',
          'course_id': '8001',
          'end_time': now.add(const Duration(days: 6)).toIso8601String(),
          'type': 'homework',
        }),
        Todo.fromJson({
          'id': '102',
          'title': '第五章随堂小测',
          'course_name': '微积分（甲）Ⅰ',
          'course_id': '8001',
          'end_time': now.add(const Duration(days: 1)).toIso8601String(),
          'type': 'quiz',
        }),
        Todo.fromJson({
          'id': '103',
          'title': '读零件图作业',
          'course_name': '工程图学',
          'course_id': '99642',
          'end_time': now.add(const Duration(days: 2)).toIso8601String(),
          'type': 'homework',
        }),
      ];

      // 已在浙大钉/网页提交后从 /api/todos 消失、但仍在本地 taskList 中的历史同步作业
      final submittedTask = Task(
        summary: '作业：第十四次作业',
        type: TaskType.homework,
        status: TaskStatus.completed,
        startTime: now.subtract(const Duration(days: 3)),
        endTime: now.add(const Duration(days: 4)),
        repeatEndsTime: now.add(const Duration(days: 4)),
        description:
            '课程：微积分（甲）Ⅰ\n来源：学在浙大\n提交：https://courses.zju.edu.cn/course/8001/learning-activity#/100?view=scores',
        fromUid: 'courses-todo:100',
      );

      final candidates = SharedHomeworkService.buildCandidates(
        todos: todos,
        tasks: [submittedTask],
        statusLookup: (_) => const {},
        now: now,
      );

      // 小测 102 被过滤；待交 103 (剩2天) -> 待交 101 (剩6天) -> 已交 100
      expect(candidates.map((c) => c.activityId).toList(), [
        '103',
        '101',
        '100',
      ]);
      expect(candidates[0].title, equals('读零件图作业'));
      expect(candidates[0].isSubmitted, isFalse);
      expect(candidates[2].title, equals('第十四次作业'));
      expect(candidates[2].courseId, equals('8001'));
      expect(candidates[2].isSubmitted, isTrue);
    });

    testWidgets(
      'HomeworkSubmissionPage 传入分享附件与 autoPromptSubmit 时自动挂载附件并弹出确认框，支持取消补充留言后再提交',
      (tester) async {
        late Directory tempDir;
        late File sharedFile;
        late int fileLen;
        late HttpServer server;
        Map<String, dynamic>? submittedPayload;

        await tester.runAsync(() async {
          tempDir = await Directory.systemTemp.createTemp(
            'share_submit_widget_',
          );
          sharedFile = File('${tempDir.path}/微积分作业14.pdf');
          await sharedFile.writeAsBytes(
            utf8.encode('%PDF-1.4 dummy homework content %%EOF'),
            flush: true,
          );
          fileLen = await sharedFile.length();

          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          server.listen((HttpRequest req) async {
            final path = req.uri.path;
            if (req.method == 'GET' &&
                path.contains('/homework-activities/1158609')) {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'id': 1158609,
                  'title': '第十四次作业',
                  'type': 'homework',
                  'description': '<p>请提交 PDF 格式解答</p>',
                  'allow_retract': true,
                }),
              );
              await req.response.close();
              return;
            }
            if (req.method == 'GET' &&
                path == '/api/activities/1158609/submissions') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'submissions': submittedPayload == null
                      ? const []
                      : [
                          {
                            'id': 501,
                            'is_draft': false,
                            'comment': submittedPayload!['comment'],
                            'uploads': [
                              {'name': '微积分作业14.pdf', 'size': fileLen},
                            ],
                          },
                        ],
                }),
              );
              await req.response.close();
              return;
            }
            if (req.method == 'GET' &&
                path == '/api/course/99642/activity-reads-for-user') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'activity_reads': [
                    {
                      'activity_id': 1158609,
                      'completeness': submittedPayload == null
                          ? 'incomplete'
                          : 'full',
                    },
                  ],
                }),
              );
              await req.response.close();
              return;
            }
            if (req.method == 'POST' && path == '/api/uploads') {
              await req.drain<void>();
              req.response.statusCode = HttpStatus.created;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'id': 778899,
                  'upload_url':
                      'https://courses.zju.edu.cn:8443/upload/file/778899?token=t',
                }),
              );
              await req.response.close();
              return;
            }
            if (req.method == 'PUT' && path == '/upload/file/778899') {
              await req.drain<void>();
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.contentType = ContentType.json;
              req.response.write('{"file_key":"sha1_ok"}');
              await req.response.close();
              return;
            }
            if (req.method == 'POST' && path.endsWith('/submissions')) {
              final raw = await utf8.decoder.bind(req).join();
              submittedPayload = jsonDecode(raw) as Map<String, dynamic>;
              req.response.statusCode = HttpStatus.created;
              req.response.headers.contentType = ContentType.json;
              req.response.write('{"id":501}');
              await req.response.close();
              return;
            }
            await req.drain<void>();
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
          });
        });

        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = _LoopbackRewriteHttpOverrides(server.port);
        Courses.setCachedSessionForTesting(
          Cookie('session', 'mock_test_session'),
        );

        try {
          await tester.runAsync(() async {
            final todo = Todo.fromJson({
              'id': '1158609',
              'title': '第十四次作业',
              'course_name': '微积分（甲）Ⅰ',
              'course_id': '99642',
              'end_time': '2026-12-30T15:59:00Z',
              'type': 'homework',
            });

            await tester.pumpWidget(
              _wrapTestApp(
                HomeworkSubmissionPage(
                  todo: todo,
                  initialAttachments: [
                    {
                      'name': '微积分作业14.pdf',
                      'size': fileLen,
                      'path': sharedFile.path,
                    },
                  ],
                  autoPromptSubmit: true,
                ),
              ),
            );

            for (var i = 0; i < 20; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 40));
              await tester.pump();
              if (find.text('确认提交作业').evaluate().isNotEmpty) break;
            }
          });
          await tester.pump(const Duration(milliseconds: 350));

          // 1. 验证自动弹出了「确认提交作业」对话框且包含预挂载的文件名
          expect(find.text('确认提交作业'), findsOneWidget);
          expect(find.textContaining('微积分作业14.pdf'), findsWidgets);

          // 2. 点击「取消」，验证附件依旧保留在「待提交附件 (1)」，允许补充留言
          await tester.tap(find.text('取消'));
          await tester.pump(const Duration(milliseconds: 350));

          expect(find.text('待提交附件 (1)'), findsOneWidget);
          expect(find.text('提交作业 (1 个附件)'), findsOneWidget);

          await tester.enterText(
            find.byType(CupertinoTextField),
            '已完成全部题目，请老师批阅',
          );
          await tester.pump();

          // 3. 点击提交按钮弹出确认框，并在 runAsync 真实 I/O 区域中确认提交
          await tester.tap(find.text('提交作业 (1 个附件)'));
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('确认提交作业'), findsOneWidget);

          await tester.runAsync(() async {
            await tester.tap(find.text('确定提交'));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 350));
            for (var i = 0; i < 30; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 40));
              await tester.pump();
              if (submittedPayload != null) break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 280));
            await tester.pump();
          });
          await tester.pump(const Duration(milliseconds: 350));

          expect(submittedPayload, isNotNull);
          expect(submittedPayload!['uploads'], equals([778899]));
          expect(submittedPayload!['comment'], equals('已完成全部题目，请老师批阅'));
          expect(find.text('提交成功'), findsOneWidget);
        } finally {
          Courses.setCachedSessionForTesting(null);
          HttpOverrides.global = prevOverrides;
          await tester.runAsync(() async {
            await server.close(force: true);
            await tempDir.delete(recursive: true);
          });
        }
      },
    );
  });
}
