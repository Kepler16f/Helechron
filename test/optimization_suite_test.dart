import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';

import 'package:celechron/database/database_helper.dart';
import 'package:celechron/design/theme/ael_theme_config.dart';
import 'package:celechron/http/zjuServices/network_defense.dart';
import 'package:celechron/model/exam.dart';
import 'package:celechron/model/location_mapper.dart';
import 'package:celechron/model/option.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/semester.dart';
import 'package:celechron/model/task.dart';
import 'package:celechron/model/todo.dart';
import 'package:celechron/services/backup_service.dart';
import 'package:celechron/services/exam_reminder_service.dart';
import 'package:celechron/services/homework_image_cache.dart';
import 'package:celechron/services/secure_storage_service.dart';
import 'package:celechron/services/shared_homework_service.dart';
import 'package:celechron/services/storage_cache_service.dart';
import 'package:celechron/services/todo_task_sync.dart';
import 'package:celechron/services/update_service.dart';
import 'package:celechron/utils/platform_features.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    PlatformFeatures.debugOverride = null;
    HomeworkImageCache.instance.clear();
    CoursesTodoCache.invalidate();
    FlutterSecureStorage.setMockInitialValues({});
    Get.reset();
  });

  group('network_defense scoped TLS', () {
    test('allows self-signed fallback only for ZJU / internal hosts', () {
      expect(shouldAllowSelfSignedCert('courses.zju.edu.cn'), isTrue);
      expect(shouldAllowSelfSignedCert('livepgc.cmc.zju.edu.cn'), isTrue);
      expect(shouldAllowSelfSignedCert('10.10.1.1'), isTrue);
      expect(shouldAllowSelfSignedCert('api.github.com'), isFalse);
      expect(shouldAllowSelfSignedCert('github.com'), isFalse);
      expect(shouldAllowSelfSignedCert('example.com'), isFalse);
    });
  });

  group('secure_storage_service encryption & migration', () {
    test('migrates legacy plaintext box into AES-256 encrypted box on mobile', () async {
      final tempDir = await Directory.systemTemp.createTemp('helechron_sec_');
      try {
        await Hive.close();
        Hive.init(tempDir.path);
        PlatformFeatures.debugOverride = DebugPlatformOverride.android;

        final legacyBox = await Hive.openBox<String>('celechron_secure_store');
        await legacyBox.put('username', '3240000123');
        await legacyBox.put('password', 'super_secret_pw');
        await legacyBox.flush();
        await legacyBox.close();

        final cipher = HiveAesCipher(List<int>.generate(32, (i) => i + 1));
        FlutterSecureStorage.disableMockForTesting(desktopCipher: cipher);

        const storage = FlutterSecureStorage();
        final user = await storage.read(key: 'username');
        final pass = await storage.read(key: 'password');
        expect(user, equals('3240000123'));
        expect(pass, equals('super_secret_pw'));

        // Legacy plaintext file should be deleted after migration
        expect(await Hive.boxExists('celechron_secure_store'), isFalse);
        expect(await Hive.boxExists('celechron_secure_store_enc'), isTrue);

        // Raw encrypted file bytes should NOT contain plaintext password
        final encFile = File(
          '${tempDir.path}${Platform.pathSeparator}celechron_secure_store_enc.hive',
        );
        expect(await encFile.exists(), isTrue);
        final rawText = latin1.decode(await encFile.readAsBytes());
        expect(rawText.contains('super_secret_pw'), isFalse);
      } finally {
        FlutterSecureStorage.setMockInitialValues({});
        PlatformFeatures.debugOverride = null;
        await Hive.close();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });

  group('update_service SHA-256 & cancellation', () {
    test('extractExpectedSha256 supports sha256sum and colon formats', () {
      const hash =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      expect(
        UpdateService.extractExpectedSha256(
          '$hash  Helechron_0.2.3_android.apk',
          'Helechron_0.2.3_android.apk',
        ),
        equals(hash),
      );
      expect(
        UpdateService.extractExpectedSha256(
          'Helechron_0.2.3_windows_arm64_setup.exe: ${hash.toUpperCase()}',
          'Helechron_0.2.3_windows_arm64_setup.exe',
        ),
        equals(hash),
      );
      expect(
        UpdateService.extractExpectedSha256(hash, 'any.apk'),
        equals(hash),
      );
      expect(
        UpdateService.extractExpectedSha256(
          '$hash  other.apk',
          'Helechron_0.2.3_android.apk',
        ),
        isNull,
      );
    });

    test('verifyFileSha256 validates match and mismatch', () async {
      final tempDir = await Directory.systemTemp.createTemp('helechron_sha_');
      try {
        final file = File('${tempDir.path}/pkg.bin');
        final data = utf8.encode('helechron-update-payload');
        await file.writeAsBytes(data);
        final realHash = sha256.convert(data).toString();
        expect(await UpdateService.verifyFileSha256(file, realHash), isTrue);
        expect(
          await UpdateService.verifyFileSha256(file, 'f' * 64),
          isFalse,
        );
      } finally {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('downloadPackage aborts and cleans partial file on cancel', () async {
      final tempDir = await Directory.systemTemp.createTemp('helechron_dl_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final chunkTimer = <Timer>[];
      server.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.contentLength = 10 * 1024 * 1024;
        req.response.add(Uint8List(4096));
        await req.response.flush();
        final t = Timer.periodic(const Duration(milliseconds: 50), (timer) {
          try {
            req.response.add(Uint8List(4096));
          } catch (_) {
            timer.cancel();
          }
        });
        chunkTimer.add(t);
      });

      try {
        await HttpOverrides.runWithHttpOverrides(() async {
          final token = UpdateDownloadToken();
          final url = 'http://127.0.0.1:${server.port}/test.apk';
          final future = UpdateService.instance.downloadPackage(
            url,
            fileName: 'test_cancel.apk',
            cancelToken: token,
            tempDirOverride: tempDir,
            onProgress: (_, _) {
              unawaited(token.cancel());
            },
          );
          final result = await future.timeout(const Duration(seconds: 5));
          expect(result, isNull);
          expect(token.isCancelled, isTrue);
          expect(
            await File('${tempDir.path}/test_cancel.apk').exists(),
            isFalse,
          );
        }, _RealHttpOverrides());
      } finally {
        for (final t in chunkTimer) {
          t.cancel();
        }
        await server.close(force: true);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });

  group('homework_image_cache LRU', () {
    test('evicts by maxEntries, maxBytes, and skips oversized entries', () {
      final cache = HomeworkImageCache(maxEntries: 2, maxBytes: 10);
      cache.put('a', Uint8List(4));
      cache.put('b', Uint8List(4));
      expect(cache.keysInLruOrder, equals(['a', 'b']));

      // Access 'a' so 'b' becomes oldest
      expect(cache.get('a'), isNotNull);
      expect(cache.keysInLruOrder, equals(['b', 'a']));

      // Inserting 'c' evicts 'b'
      cache.put('c', Uint8List(4));
      expect(cache.containsKey('b'), isFalse);
      expect(cache.containsKey('a'), isTrue);
      expect(cache.containsKey('c'), isTrue);

      // Byte budget forces eviction of 'a' when adding 7-byte entry
      cache.put('d', Uint8List(7));
      expect(cache.totalBytes, lessThanOrEqualTo(10));
      expect(cache.containsKey('d'), isTrue);

      // Oversized entry is ignored without wiping cache
      cache.put('huge', Uint8List(11));
      expect(cache.containsKey('huge'), isFalse);
      expect(cache.totalBytes, equals(7));

      cache.clear();
      expect(cache.totalBytes, equals(0));
      expect(cache.entryCount, equals(0));
    });
  });

  group('storage_cache_service cleanup & protection', () {
    test('prunes stale staging files and refuses deleting user files', () async {
      final tempDir = await Directory.systemTemp.createTemp('helechron_cache_');
      final userDir = await Directory.systemTemp.createTemp('helechron_user_');
      try {
        final staleFile = File(
          '${tempDir.path}/shared_homework/slot_old/old.pdf',
        )..createSync(recursive: true);
        staleFile.writeAsBytesSync(List<int>.filled(128, 1));
        staleFile.setLastModifiedSync(
          DateTime.now().subtract(const Duration(hours: 30)),
        );

        final freshFile = File(
          '${tempDir.path}/picked_homework/slot_new/new.pdf',
        )..createSync(recursive: true);
        freshFile.writeAsBytesSync(List<int>.filled(64, 2));

        final userFile = File('${userDir.path}/important.pdf')
          ..writeAsBytesSync(List<int>.filled(32, 3));

        final freed = await StorageCacheService.instance.pruneStaleStagingFiles(
          tempDirOverride: tempDir,
        );
        expect(freed, equals(128));
        expect(await staleFile.exists(), isFalse);
        expect(await freshFile.exists(), isTrue);

        // Refuses deleting unmanaged user file
        expect(
          await StorageCacheService.instance.deleteStagingFileIfManaged(
            userFile.path,
            tempDirOverride: tempDir,
          ),
          isFalse,
        );
        expect(await userFile.exists(), isTrue);

        // Deletes managed fresh staging file
        expect(
          await StorageCacheService.instance.deleteStagingFileIfManaged(
            freshFile.path,
            tempDirOverride: tempDir,
          ),
          isTrue,
        );
        expect(await freshFile.exists(), isFalse);
      } finally {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
        if (await userDir.exists()) await userDir.delete(recursive: true);
      }
    });
  });

  group('backup_service v2 round-trip & v1 compatibility', () {
    test('round-trips extended options and accepts v1 bundles', () async {
      final tempDir = await Directory.systemTemp.createTemp('helechron_bk_');
      try {
        await Hive.close();
        Hive.init(tempDir.path);
        final db = DatabaseHelper();
        await db.init();
        final option = db.getOption();
        option.pushOnExamReminder.value = false;
        option.brightnessMode.value = BrightnessMode.dark;
        option.themeColorSource.value = ThemeColorSource.custom;
        option.themeSeedColorValue.value = 0xFF003F88;
        option.themePaletteStyle.value = ThemePaletteStyle.vibrant;
        option.themeContrastLevel.value = ThemeContrastLevel.high;
        option.downloadPath.value = '/custom/courseware';
        await TodoTaskSync.setAutoSyncEnabled(false);
        TodoTaskSync.recordHomeworkStatus('hw_42', completeness: 'full', score: 96);

        final scholar = Scholar();
        Get.put(db, tag: 'db');
        Get.put(scholar.obs, tag: 'scholar');
        Get.put(<Task>[].obs, tag: 'taskList');
        Get.put(DateTime.now().obs, tag: 'taskListLastUpdate');
        Get.put(option, tag: 'option');

        final bundle = BackupService.buildBundle(db, scholar, option);
        expect(bundle['version'], equals(2));

        // Reset values before restore
        option.pushOnExamReminder.value = true;
        option.brightnessMode.value = BrightnessMode.light;
        option.themeSeedColorValue.value = 0xFF007AFF;
        option.downloadPath.value = '';
        await TodoTaskSync.setAutoSyncEnabled(true);
        TodoTaskSync.clearHomeworkStatus('hw_42');

        final err = await BackupService.restoreFromContent(jsonEncode(bundle));
        expect(err, isNull);
        expect(option.pushOnExamReminder.value, isFalse);
        expect(option.brightnessMode.value, equals(BrightnessMode.dark));
        expect(option.themeColorSource.value, equals(ThemeColorSource.custom));
        expect(option.themeSeedColorValue.value, equals(0xFF003F88));
        expect(option.themePaletteStyle.value, equals(ThemePaletteStyle.vibrant));
        expect(option.themeContrastLevel.value, equals(ThemeContrastLevel.high));
        expect(option.downloadPath.value, equals('/custom/courseware'));
        expect(TodoTaskSync.isAutoSyncEnabled(), isFalse);
        expect(TodoTaskSync.getHomeworkStatus('hw_42')?['score'], equals(96));

        // Backward compatible with v1 bundle
        final v1 = jsonEncode({
          'app': 'helechron',
          'type': 'helechron_backup',
          'version': 1,
          'tasks': <dynamic>[],
          'options': {'workTimeMinutes': 50},
        });
        expect(await BackupService.restoreFromContent(v1), isNull);
        expect(option.workTime.value.inMinutes, equals(50));
      } finally {
        Get.reset();
        await Hive.close();
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      }
    });
  });

  group('exam_reminder_service migration', () {
    test('migrates notifiedExamIds from legacy secure storage into dbOptions', () async {
      final tempDir = await Directory.systemTemp.createTemp('helechron_exam_');
      try {
        await Hive.close();
        Hive.init(tempDir.path);
        final box = await Hive.openBox('dbOptions');
        final futureExamStart = DateTime.now().add(const Duration(days: 5));
        final key = 'exam1_final_${futureExamStart.millisecondsSinceEpoch}';
        FlutterSecureStorage.setMockInitialValues({
          'notifiedExamIds': jsonEncode([key]),
        });

        final sem = Semester('2026-2027秋冬');
        sem.exams.add(
          Exam.fromJson({
            'id': 'exam1',
            'name': '微积分',
            'type': ExamType.finalExam.index,
            'time': [
              futureExamStart.toIso8601String(),
              futureExamStart.add(const Duration(hours: 2)).toIso8601String(),
            ],
            'location': '紫金港东1A-101',
          }),
        );
        final scholar = Scholar()..semesters = [sem];

        await ExamReminderService.checkAndNotifyUpcomingExams(
          scholar,
          force: true,
        );

        final stored = box.get('notified_exam_ids');
        expect(stored, isA<List>());
        expect((stored as List).contains(key), isTrue);
        expect(
          await const FlutterSecureStorage().read(key: 'notifiedExamIds'),
          isNull,
        );
      } finally {
        FlutterSecureStorage.setMockInitialValues({});
        await Hive.close();
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      }
    });
  });

  group('location_mapper all 6 campuses', () {
    test('maps buildings for 紫金港, 玉泉, 西溪, 华家池, 之江, and 海宁/国际校区', () {
      expect(
        CalendarLocationMapper.mapForCalendar('紫金港东1A-101'),
        contains('东一教学楼'),
      );
      expect(
        CalendarLocationMapper.mapForCalendar('玉泉教7-201'),
        contains('玉泉第七教学大楼'),
      );
      expect(
        CalendarLocationMapper.mapForCalendar('西溪西一-102'),
        contains('西一教学楼'),
      );
      expect(
        CalendarLocationMapper.mapForCalendar('华家池中心南楼-301'),
        contains('华家池中心南楼'),
      );
      expect(
        CalendarLocationMapper.mapForCalendar('之江慎思堂-105'),
        contains('慎思堂'),
      );
      expect(
        CalendarLocationMapper.mapForCalendar('海宁教学楼A-204'),
        contains('国际校区教学楼A'),
      );
      expect(
        CalendarLocationMapper.mapForCalendar('国际校区A楼-204'),
        contains('国际校区教学楼A'),
      );
    });
  });

  group('CoursesTodoCache & SharedHomeworkService re-entry', () {
    test('CoursesTodoCache caches and invalidates when Hive JSON changes', () async {
      final tempDir = await Directory.systemTemp.createTemp('helechron_todo_');
      try {
        await Hive.close();
        Hive.init(tempDir.path);
        final box = await Hive.openBox('dbOriginalWebPage');
        await box.put(
          'courses_todo',
          jsonEncode({
            'todo_list': [
              {
                'id': '1001',
                'course_id': 'c1',
                'title': 'HW1',
                'course_name': '高数',
                'is_student': true,
              },
            ],
          }),
        );
        expect(CoursesTodoCache.lookupCourseId('1001'), equals('c1'));
        expect(CoursesTodoCache.getCachedTodos().length, equals(1));

        // Update JSON -> cache invalidates automatically
        await box.put(
          'courses_todo',
          jsonEncode({
            'todo_list': [
              {
                'id': '1001',
                'course_id': 'c2',
                'title': 'HW1',
                'course_name': '高数',
                'is_student': true,
              },
              {
                'id': '1002',
                'course_id': 'c3',
                'title': 'HW2',
                'course_name': '线代',
                'is_student': true,
              },
            ],
          }),
        );
        expect(CoursesTodoCache.lookupCourseId('1001'), equals('c2'));
        expect(CoursesTodoCache.lookupCourseId('1002'), equals('c3'));
        expect(CoursesTodoCache.getCachedTodos().length, equals(2));
      } finally {
        CoursesTodoCache.invalidate();
        await Hive.close();
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      }
    });

    test('active-page receiver registers and unregisters cleanly', () {
      var received = 0;
      void listener(List<Map<String, dynamic>> files) {
        received += files.length;
      }

      SharedHomeworkService.instance.registerActivePage('act_1', listener);
      SharedHomeworkService.instance.unregisterActivePage('act_1', listener);
      expect(received, equals(0));
    });
  });
}
