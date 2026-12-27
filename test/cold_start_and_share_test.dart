import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Theme;
import 'package:flutter/services.dart';
import 'package:flutter_miuix/miuix.dart' show MiuixTheme;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/theme/ael_theme_config.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/http/zjuServices/courses.dart';
import 'package:celechron/model/course.dart';
import 'package:celechron/model/option.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/semester.dart';
import 'package:celechron/page/scholar/course_detail/courseware_batch_page.dart';
import 'package:celechron/page/scholar/scholar_view.dart';
import 'package:celechron/services/file_download_share_helper.dart';
import 'package:celechron/services/secure_storage_service.dart';
import 'package:celechron/utils/platform_features.dart';

Widget _wrapApp(Widget child) {
  final bundle = AelThemeEngine.resolve(
    brightness: Brightness.light,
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

  testWidgets(
    'Cold-start ScholarPage renders without gray ErrorWidget even when OptionController is not registered',
    (tester) async {
      final semester = Semester('2026-2027秋冬');
      semester.courses['c1'] = Course.fromJson(const {
        'id': 'c1',
        'name': '高等数学',
        'confirmed': true,
        'credit': 4.0,
        'sessions': <dynamic>[],
        'exams': <dynamic>[],
      });
      final scholar = Scholar()
        ..isLogan = true
        ..username = '3240000001'
        ..semesters = [semester]
        ..gpa = [4.5, 3.8, 3.7, 92.0]
        ..credit = 24.0
        ..majorGpaAndCredit = [4.6, 18.0];

      Get.put(scholar.obs, tag: 'scholar');
      Get.put(
        Option(
          workTime: const Duration(minutes: 45).obs,
          restTime: const Duration(minutes: 15).obs,
          allowTime: <DateTime, DateTime>{}.obs,
          gpaStrategy: GpaStrategy.first.obs,
          pushOnGradeChange: true.obs,
          pushOnDdlReminder: true.obs,
          brightnessMode: BrightnessMode.system.obs,
          courseIdMappingList: <CourseIdMap>[].obs,
          hideHomeGpa: false.obs,
          asyncRefresh: true.obs,
          calendarReminderMode: CalendarReminderMode.notification.obs,
          bottomBarFloating: false.obs,
          bottomBarImmersiveLight: false.obs,
          bottomBarMaterialLevel: 10.obs,
        ),
        tag: 'option',
      );
      // Intentionally do NOT register OptionController(tag: 'optionController')
      // to simulate jumping straight to the 学业 tab on cold start.

      await tester.pumpWidget(_wrapApp(ScholarPage()));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byType(ErrorWidget), findsNothing);
      expect(find.text('学业'), findsOneWidget);
      expect(find.text('成绩'), findsOneWidget);
      expect(find.text('4.50'), findsOneWidget);
      expect(find.text('课程'), findsWidgets);

      // Dispose GetX controllers (including ScholarController's periodic timer)
      // before Flutter test framework checks pending timers on teardown.
      await tester.pumpWidget(const SizedBox.shrink());
      Get.deleteAll(force: true);
      Get.reset();
    },
  );

  test('FileDownloadShareHelper infers accurate Office OpenXML MIME types', () {
    expect(
      FileDownloadShareHelper.inferMimeType('第1讲.pptx'),
      equals(
        'application/vnd.openxmlformats-officedocument.presentationml.presentation',
      ),
    );
    expect(
      FileDownloadShareHelper.inferMimeType('实验报告.docx'),
      equals(
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      ),
    );
    expect(
      FileDownloadShareHelper.inferMimeType('数据表.xlsx'),
      equals(
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      ),
    );
    expect(
      FileDownloadShareHelper.inferMimeType('讲义.pdf'),
      equals('application/pdf'),
    );
  });

  test(
    'FileDownloadShareHelper.shareFiles invokes native shareFiles channel when available',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'helechron_share_test_',
      );
      final sampleFile = File('${tempDir.path}/lecture1.pdf');
      await sampleFile.writeAsBytes([0x25, 0x50, 0x44, 0x46, 0x2D]);

      const nativeChannel = MethodChannel('top.celechron.helechron/native');
      const sharePlusChannel = MethodChannel('dev.fluttercommunity.plus/share');

      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (call) async {
            calls.add(call);
            if (call.method == 'shareFiles') return true;
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(sharePlusChannel, (call) async {
            calls.add(call);
            return 'ok';
          });

      try {
        PlatformFeatures.debugOverride = DebugPlatformOverride.ohos;
        final ok = await FileDownloadShareHelper.shareFiles(
          [sampleFile],
          mimeTypes: const ['application/pdf'],
          subject: 'lecture1.pdf',
        );
        expect(ok, isTrue);
        expect(calls, isNotEmpty);
      } finally {
        PlatformFeatures.debugOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(sharePlusChannel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    },
  );

  test(
    'Download record persists across restarts even for sandboxed external SAF paths',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'helechron_record_test_',
      );
      final recordsPath = '${tempDir.path}/download_records.json';
      FileDownloadShareHelper.setRecordsFilePathForTest(recordsPath);

      const nativeChannel = MethodChannel('top.celechron.helechron/native');
      bool? mockNativeExists;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (call) async {
            if (call.method == 'checkSavedFileExists') return mockNativeExists;
            return null;
          });

      try {
        PlatformFeatures.debugOverride = DebugPlatformOverride.ohos;
        const key = 'courseware|学在浙大_101_202_lec1.pdf';
        const externalPath = '/storage/emulated/0/Download/课件/lec1.pdf';
        await FileDownloadShareHelper.saveDownloadRecord(
          key,
          savedPath: externalPath,
          fileName: 'lec1.pdf',
          mimeType: 'application/pdf',
        );

        // Simulate app restart by clearing in-memory cache
        FileDownloadShareHelper.setRecordsFilePathForTest(recordsPath);

        // Case 1: Native check indeterminate (null) under scoped storage -> keep memory
        mockNativeExists = null;
        final recIndeterminate =
            await FileDownloadShareHelper.getDownloadRecord(key);
        expect(recIndeterminate, isNotNull);
        expect(recIndeterminate!.savedPath, equals(externalPath));
        expect(recIndeterminate.fileName, equals('lec1.pdf'));

        // Case 2: Native check confirms exists (true) -> keep memory
        mockNativeExists = true;
        final recPresent = await FileDownloadShareHelper.getDownloadRecord(key);
        expect(recPresent, isNotNull);

        // Case 3: Native check explicitly confirms deleted (false) -> return null
        mockNativeExists = false;
        final recDeleted = await FileDownloadShareHelper.getDownloadRecord(key);
        expect(recDeleted, isNull);
      } finally {
        PlatformFeatures.debugOverride = null;
        FileDownloadShareHelper.setRecordsFilePathForTest(null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    },
  );

  test(
    'Batch filename disambiguation, ZIP bundling, and multi-file native share preserve ALL files',
    () async {
      final used = <String>{};
      expect(
        FileDownloadShareHelper.disambiguateFileName('课件.pdf', used),
        equals('课件.pdf'),
      );
      expect(
        FileDownloadShareHelper.disambiguateFileName('课件.pdf', used),
        equals('课件 (2).pdf'),
      );
      expect(
        FileDownloadShareHelper.disambiguateFileName('课件.pdf', used),
        equals('课件 (3).pdf'),
      );

      final tempDir = await Directory.systemTemp.createTemp(
        'helechron_multi_share_',
      );
      final dirA = await Directory('${tempDir.path}/a').create();
      final dirB = await Directory('${tempDir.path}/b').create();
      final f1 = File('${dirA.path}/lec1.pdf')..writeAsStringSync('FILE_1');
      final f2 = File('${dirB.path}/lec1.pdf')..writeAsStringSync('FILE_2');
      final f3 = File('${tempDir.path}/lec3.pptx')..writeAsStringSync('FILE_3');

      const pathProviderChannel = MethodChannel(
        'plugins.flutter.io/path_provider',
      );
      const nativeChannel = MethodChannel('top.celechron.helechron/native');
      List<dynamic>? sharedPaths;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
            return tempDir.path;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (call) async {
            if (call.method == 'shareFiles') {
              sharedPaths = (call.arguments as Map)['paths'] as List<dynamic>?;
              return true;
            }
            return null;
          });

      try {
        PlatformFeatures.debugOverride = DebugPlatformOverride.ohos;
        // 1. Direct multi-file share passes all 3 files (not just the last one)
        final ok = await FileDownloadShareHelper.shareFiles(
          [f1, f2, f3],
          mimeTypes: const [
            'application/pdf',
            'application/pdf',
            'application/vnd.openxmlformats-officedocument.presentationml.presentation',
          ],
          subject: '高数_课程课件',
        );
        expect(ok, isTrue);
        expect(sharedPaths, isNotNull);
        expect(sharedPaths!.length, equals(3));

        // 2. ZIP bundle preserves all 3 files with disambiguated names
        final zipFile = await FileDownloadShareHelper.bundleFilesToZip([
          f1,
          f2,
          f3,
        ], zipBaseName: '高数_课程课件_3个文件');
        expect(zipFile, isNotNull);
        final decoded = ZipDecoder().decodeBytes(await zipFile!.readAsBytes());
        expect(decoded.length, equals(3));
        expect(
          decoded.map((e) => e.name).toSet(),
          equals({'lec1.pdf', 'lec1 (2).pdf', 'lec3.pptx'}),
        );

        // 3. Flattening multiple PPT slide ZIP archives preserves all lessons & slides in one ZIP
        final pptA = Archive()
          ..addFile(ArchiveFile.string('PPT_001_10s.jpg', 'IMG_A1'))
          ..addFile(ArchiveFile.string('PPT_002_20s.jpg', 'IMG_A2'));
        final pptB = Archive()
          ..addFile(ArchiveFile.string('PPT_001_15s.jpg', 'IMG_B1'));
        final pptZip1 = File('${tempDir.path}/高数_01_切片课件.zip')
          ..writeAsBytesSync(ZipEncoder().encode(pptA));
        final pptZip2 = File('${tempDir.path}/高数_02_切片课件.zip')
          ..writeAsBytesSync(ZipEncoder().encode(pptB));
        final mergedPptZip = await FileDownloadShareHelper.bundleFilesToZip(
          [pptZip1, pptZip2],
          zipBaseName: '高数_PPT课件_2个文件',
          flattenNestedZips: true,
        );
        expect(mergedPptZip, isNotNull);
        final mergedPptDecoded = ZipDecoder().decodeBytes(
          await mergedPptZip!.readAsBytes(),
        );
        expect(
          mergedPptDecoded.map((e) => e.name).toSet(),
          equals({
            '高数_01_切片课件/PPT_001_10s.jpg',
            '高数_01_切片课件/PPT_002_20s.jpg',
            '高数_02_切片课件/PPT_001_15s.jpg',
          }),
        );

        // 4. Merging multiple subtitle TXT files preserves every lesson in order
        final sub1 = File('${tempDir.path}/高数_01_语音字幕.txt')
          ..writeAsStringSync('[00:01] 第一讲内容');
        final sub2 = File('${tempDir.path}/高数_02_语音字幕.txt')
          ..writeAsStringSync('[00:02] 第二讲内容');
        final mergedTxt =
            await FileDownloadShareHelper.bundleTextFilesToMergedTxt([
              sub1,
              sub2,
            ], mergedBaseName: '高数_语音字幕_2节合集');
        expect(mergedTxt, isNotNull);
        final mergedContent = await mergedTxt!.readAsString();
        expect(mergedContent, contains('[1/2] 高数_01_语音字幕.txt'));
        expect(mergedContent, contains('第一讲内容'));
        expect(mergedContent, contains('[2/2] 高数_02_语音字幕.txt'));
        expect(mergedContent, contains('第二讲内容'));
      } finally {
        PlatformFeatures.debugOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    },
  );

  testWidgets(
    'CoursewareBatchPage omits duplicate per-item download/share buttons and shows downloaded state',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('helechron_cw_ui_');
      final downloadedFile = File('${tempDir.path}/第01讲_绪论.pdf')
        ..writeAsStringSync('PDF_DATA');

      Get.put(
        Option(
          workTime: const Duration(minutes: 45).obs,
          restTime: const Duration(minutes: 15).obs,
          allowTime: <DateTime, DateTime>{}.obs,
          gpaStrategy: GpaStrategy.first.obs,
          pushOnGradeChange: true.obs,
          pushOnDdlReminder: true.obs,
          brightnessMode: BrightnessMode.system.obs,
          courseIdMappingList: <CourseIdMap>[].obs,
          hideHomeGpa: false.obs,
          asyncRefresh: true.obs,
          calendarReminderMode: CalendarReminderMode.notification.obs,
          bottomBarFloating: false.obs,
          bottomBarImmersiveLight: false.obs,
          bottomBarMaterialLevel: 10.obs,
          downloadPath: tempDir.path.obs,
        ),
        tag: 'option',
      );

      final course = Course.fromJson(const {'name': '微积分', 'id': 'MATH101'});
      const items = [
        CoursewareItem(
          name: '第01讲_绪论.pdf',
          sectionTitle: '第一章',
          sizeBytes: 2048,
          uploadId: 1,
          source: '学在浙大',
        ),
        CoursewareItem(
          name: '第02讲_极限.pdf',
          sectionTitle: '第二章',
          sizeBytes: 4096,
          uploadId: 2,
          source: '学在浙大',
        ),
      ];

      try {
        FileDownloadShareHelper.setRecordsFilePathForTest(
          '${tempDir.path}/download_records.json',
        );
        expect(downloadedFile.existsSync(), isTrue);
        await tester.pumpWidget(
          _wrapApp(
            CoursewareBatchPage(course: course, itemsLoader: () async => items),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump();
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          });
        }
        await tester.pump();

        // Downloaded item remembered & displays '已下载' tag + '打开' button
        expect(find.text('已下载'), findsOneWidget);
        expect(find.text('打开'), findsOneWidget);
        // Zero duplicated per-item '下载' pills; bottom bar has the single global '仅下载' & '分享'
        expect(find.text('下载'), findsNothing);
        expect(find.text('仅下载'), findsOneWidget);
        expect(find.text('分享'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        FileDownloadShareHelper.setRecordsFilePathForTest(null);
        await tester.pumpWidget(const SizedBox.shrink());
        Get.deleteAll(force: true);
        Get.reset();
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    },
  );

  testWidgets(
    'shareFilesWithBatchOption directly invokes native multi-file share with ALL files',
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync(
        'helechron_batch_sheet_',
      );
      final sub1 = File('${tempDir.path}/s1.txt')..writeAsStringSync('字幕一');
      final sub2 = File('${tempDir.path}/s2.txt')..writeAsStringSync('字幕二');

      const pathProviderChannel = MethodChannel(
        'plugins.flutter.io/path_provider',
      );
      const nativeChannel = MethodChannel('top.celechron.helechron/native');
      List<dynamic>? sharedPaths;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
            return tempDir.path;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (call) async {
            if (call.method == 'shareFiles') {
              sharedPaths = (call.arguments as Map)['paths'] as List<dynamic>?;
              return true;
            }
            return null;
          });

      bool? shareResult;
      try {
        PlatformFeatures.debugOverride = DebugPlatformOverride.ohos;
        await tester.pumpWidget(
          _wrapApp(
            Builder(
              builder: (ctx) => CupertinoButton(
                onPressed: () {
                  FileDownloadShareHelper.shareFilesWithBatchOption(
                    ctx,
                    [sub1, sub2],
                    mimeTypes: const ['text/plain', 'text/plain'],
                    subject: '高数_语音字幕',
                  ).then((v) => shareResult = v);
                },
                child: const Text('触发批量分享'),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('触发批量分享'));
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          });
          if (shareResult != null) break;
        }
        expect(find.text('分享 2 个文件'), findsNothing);
        expect(shareResult, isTrue);
        expect(sharedPaths, isNotNull);
        expect(sharedPaths!.length, equals(2));
        expect(sharedPaths, contains(sub1.path));
        expect(sharedPaths, contains(sub2.path));
      } finally {
        PlatformFeatures.debugOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
        await tester.pumpWidget(const SizedBox.shrink());
        try {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        } catch (_) {}
      }
    },
  );

  test(
    'Zhiyun lesson download records unify batch and player keys and persist share store recovery',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'helechron_zhiyun_rec_',
      );
      final recordsPath = '${tempDir.path}/download_records.json';
      FileDownloadShareHelper.setRecordsFilePathForTest(recordsPath);

      const pathProviderChannel = MethodChannel(
        'plugins.flutter.io/path_provider',
      );
      const nativeChannel = MethodChannel('top.celechron.helechron/native');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
            return tempDir.path;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (call) async {
            if (call.method == 'checkSavedFileExists') return null;
            return null;
          });

      try {
        final srcFile = File('${tempDir.path}/source.txt')
          ..writeAsStringSync('[00:01] 讲课内容');
        final canonicalKey = FileDownloadShareHelper.zhiyunLessonRecordKey(
          'sub_999',
          isSubtitle: true,
        );
        final cached = await FileDownloadShareHelper.prepareShareCacheFile(
          '高数_20261128_第一讲_语音字幕.txt',
          sourceFile: srcFile,
          recordKey: canonicalKey,
        );
        expect(cached, isNotNull);
        expect(cached!.existsSync(), isTrue);

        // Save under legacy player key and verify batch aliases can still recognize & recover it
        await FileDownloadShareHelper.saveDownloadRecord(
          'cid_100|sub_999|txt',
          savedPath: '/storage/Users/currentUser/Download/第一讲.txt',
          fileName: '高数_20261128_第一讲_语音字幕.txt',
          mimeType: 'text/plain',
          shareCachePath: cached.path,
        );

        // Simulate cold restart
        FileDownloadShareHelper.setRecordsFilePathForTest(recordsPath);
        await srcFile.delete();

        final aliases = FileDownloadShareHelper.zhiyunLessonRecordAliases(
          subId: 'sub_999',
          courseId: 'cid_100',
          courseName: '高等数学',
          title: '第一讲',
          isSubtitle: true,
        );
        final matched = await FileDownloadShareHelper.getDownloadRecordAny(
          aliases,
        );
        expect(matched, isNotNull);
        expect(matched!.fileName, equals('高数_20261128_第一讲_语音字幕.txt'));

        final recovered =
            await FileDownloadShareHelper.recoverShareFileFromSavedPath(
              savedPath: matched.savedPath,
              fileName: matched.fileName,
              recordKey: matched.recordKey,
              shareCachePath: matched.shareCachePath,
            );
        expect(recovered, isNotNull);
        expect(await recovered!.readAsString(), equals('[00:01] 讲课内容'));
      } finally {
        FileDownloadShareHelper.setRecordsFilePathForTest(null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    },
  );

  test(
    'Courses.downloadCoursewareFile handles HTML rejection, refer_id blob, and preview=true PDF fallback',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final tempDir = await Directory.systemTemp.createTemp(
        'helechron_cw_dl_',
      );
      final client = _FakeCoursewareHttpClient((uri) {
        final full = uri.toString();
        if (full == 'https://courses.zju.edu.cn/html-login') {
          return _FakeHttpResponse(
            statusCode: HttpStatus.ok,
            contentType: 'text/html; charset=utf-8',
            bytes: utf8.encode('<html>login required</html>'),
          );
        }
        if (full == 'https://courses.zju.edu.cn/redirect-cw') {
          return _FakeHttpResponse(
            statusCode: HttpStatus.found,
            location: '/blob-cw',
            bytes: const [],
          );
        }
        if (full == 'https://courses.zju.edu.cn/blob-cw') {
          return _FakeHttpResponse(
            statusCode: HttpStatus.ok,
            contentType: 'application/pdf',
            bytes: [0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x34],
          );
        }
        if (full ==
            'https://courses.zju.edu.cn/api/uploads/55/blob?refer_id=88&refer_type=learning_activity') {
          return _FakeHttpResponse(
            statusCode: HttpStatus.ok,
            contentType: 'application/pdf',
            bytes: [0x25, 0x50, 0x44, 0x46, 0x2D, 0x4F, 0x4B],
          );
        }
        if (full ==
            'https://courses.zju.edu.cn/api/uploads/reference/document/42/url?preview=true') {
          return _FakeHttpResponse(
            statusCode: HttpStatus.ok,
            contentType: 'application/json',
            bytes: utf8.encode('{"url": "/preview/converted.pdf"}'),
          );
        }
        if (full == 'https://courses.zju.edu.cn/preview/converted.pdf') {
          return _FakeHttpResponse(
            statusCode: HttpStatus.ok,
            contentType: 'application/pdf',
            bytes: [0x25, 0x50, 0x44, 0x46, 0x2D, 0x50, 0x52, 0x45, 0x56],
          );
        }
        return _FakeHttpResponse(
          statusCode: HttpStatus.forbidden,
          bytes: const [],
        );
      });

      try {
        // 1. HTML error rejected, redirect fallback succeeds
        const item1 = CoursewareItem(
          name: '第01讲课件.pdf',
          sectionTitle: '第一章',
          sizeBytes: 8,
          directUrl: 'https://courses.zju.edu.cn/html-login',
          fallbackUrl: 'https://courses.zju.edu.cn/redirect-cw',
        );
        final saved1 = await Courses.downloadCoursewareFile(
          client,
          item: item1,
          saveDir: tempDir.path,
        );
        expect(saved1, isNotNull);
        expect(File(saved1!).existsSync(), isTrue);
        expect(File(saved1).lengthSync(), equals(8));

        // 2. Upload without reference_id downloads via refer_id=88&refer_type=learning_activity
        const item2 = CoursewareItem(
          name: '排程原档.pdf',
          sectionTitle: '作业资料',
          sizeBytes: 7,
          uploadId: 55,
          activityId: 88,
          activityType: 'homework',
        );
        final saved2 = await Courses.downloadCoursewareFile(
          client,
          item: item2,
          saveDir: tempDir.path,
        );
        expect(saved2, isNotNull);
        expect(File(saved2!).lengthSync(), equals(7));

        // 3. Preview-only PPTX resolves relative preview=true URL and updates filename to _预览.pdf
        const item3 = CoursewareItem(
          name: '第二章课件.pptx',
          sectionTitle: '第二章',
          sizeBytes: 9,
          uploadId: 10,
          referenceId: 42,
          activityId: 77,
          activityType: 'learning',
        );
        String? resolvedName;
        final saved3 = await Courses.downloadCoursewareFile(
          client,
          item: item3,
          saveDir: tempDir.path,
          onResolvedFileName: (name) => resolvedName = name,
        );
        expect(saved3, isNotNull);
        expect(resolvedName, equals('第二章课件_预览.pdf'));
        expect(saved3!.endsWith('第二章课件_预览.pdf'), isTrue);
        expect(File(saved3).lengthSync(), equals(9));
      } finally {
        client.close(force: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    },
  );
}

class _FakeHttpResponse {
  final int statusCode;
  final String contentType;
  final String? location;
  final List<int> bytes;

  _FakeHttpResponse({
    required this.statusCode,
    this.contentType = 'application/octet-stream',
    this.location,
    required this.bytes,
  });
}

class _FakeCoursewareHttpClient implements HttpClient {
  final _FakeHttpResponse Function(Uri uri) handler;

  _FakeCoursewareHttpClient(this.handler);

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _FakeHttpClientRequest(url, handler);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpClientRequest implements HttpClientRequest {
  @override
  final Uri uri;
  final _FakeHttpResponse Function(Uri uri) handler;
  @override
  final List<Cookie> cookies = <Cookie>[];
  @override
  final HttpHeaders headers = _FakeHttpHeaders();
  @override
  bool followRedirects = true;

  _FakeHttpClientRequest(this.uri, this.handler);

  @override
  Future<HttpClientResponse> close() async =>
      _FakeHttpClientResponse(handler(uri));

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpClientResponse extends StreamView<List<int>>
    implements HttpClientResponse {
  @override
  final int statusCode;
  @override
  final HttpHeaders headers;
  @override
  final List<Cookie> cookies = const <Cookie>[];
  final int _length;

  _FakeHttpClientResponse(_FakeHttpResponse raw)
    : statusCode = raw.statusCode,
      headers = _FakeHttpHeaders({
        HttpHeaders.contentTypeHeader: raw.contentType,
        if (raw.location != null) HttpHeaders.locationHeader: raw.location!,
      }),
      _length = raw.bytes.length,
      super(Stream<List<int>>.fromIterable([raw.bytes]));

  @override
  int get contentLength => _length;

  @override
  bool get isRedirect =>
      statusCode == HttpStatus.movedPermanently ||
      statusCode == HttpStatus.found ||
      statusCode == HttpStatus.seeOther ||
      statusCode == HttpStatus.temporaryRedirect ||
      statusCode == HttpStatus.permanentRedirect;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, String> _map = <String, String>{};

  _FakeHttpHeaders([Map<String, String> initial = const {}]) {
    initial.forEach((k, v) => _map[k.toLowerCase()] = v);
  }

  @override
  String? value(String name) => _map[name.toLowerCase()];

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = value.toString();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
