import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:celechron/http/spider.dart';
import 'package:celechron/model/grade.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/services/diagnostic_log_service.dart';
import 'package:celechron/services/ohos_native_service.dart';
import 'package:celechron/services/refresh_coordinator.dart';
import 'package:celechron/services/secure_storage_service.dart';
import 'package:celechron/worker/background_app_refresh.dart';

class _FakeScholar extends Scholar {
  _FakeScholar({required this.refreshBehavior});

  final Future<List<String?>> Function(_FakeScholar self) refreshBehavior;

  @override
  Future<List<String?>> refresh({
    RefreshOrigin origin = RefreshOrigin.foreground,
    void Function()? onPartialUpdate,
    void Function(List<ModuleFetchStatus> statuses)? onFetchStatus,
    void Function()? onBackgroundYield,
  }) {
    return refreshBehavior(this);
  }
}

Grade _makeGrade({
  required String id,
  required String name,
  required String original,
  double fivePoint = 4.5,
  double credit = 3.0,
}) {
  return Grade({
    'xkkh': id,
    'kcmc': name,
    'xf': credit,
    'cj': original,
    'jd': fivePoint,
  });
}

void main() {
  late List<
    ({
      int id,
      String title,
      String text,
      String? additionalText,
      AelNotificationChannel channel,
    })
  >
  sentNotifications;

  Future<bool> captureNotify({
    required int id,
    required String title,
    required String text,
    String? additionalText,
    AelNotificationChannel channel = AelNotificationChannel.general,
  }) async {
    sentNotifications.add((
      id: id,
      title: title,
      text: text,
      additionalText: additionalText,
      channel: channel,
    ));
    return true;
  }

  late Directory tempLeaseDir;

  setUp(() async {
    tempLeaseDir = await Directory.systemTemp.createTemp('helechron_lease_');
    RefreshCoordinator.debugStoreOverride = RefreshCoordinationStore(
      directory: tempLeaseDir,
    );
    sentNotifications = [];
    FlutterSecureStorage.setMockInitialValues({
      'username': '3230100001',
      'password': 'secret',
      'pushOnGradeChange': 'true',
      'pushOnDdlReminder': 'false',
      'pushOnGradeChangeFuse': '1',
      'gpa': '4.5',
      'gradedCourseCount': '1',
    });
  });

  tearDown(() async {
    RefreshCoordinator.debugStoreOverride = null;
    if (await tempLeaseDir.exists()) {
      await tempLeaseDir.delete(recursive: true);
    }
  });

  test('missing credentials skips background refresh with zero notifications', () async {
    FlutterSecureStorage.setMockInitialValues({
      'pushOnGradeChange': 'true',
      'pushOnGradeChangeFuse': '1',
    });

    await refreshScholar(
      scholarBuilder: () =>
          _FakeScholar(refreshBehavior: (_) async => throw StateError('unused')),
      sendNotification: captureNotify,
      skipExamReminder: true,
    );

    expect(sentNotifications, isEmpty);
  });

  test(
    'login failure or grade module exception never triggers false alert and never wipes baseline',
    () async {
      const storage = FlutterSecureStorage();
      final baseline = {
        'username': '3230100001',
        'grades': {
          '(2026-2027-1)-CS101-1': {
            'name': '数据结构',
            'original': '92',
            'fivePoint': 4.5,
            'credit': 3.5,
          },
        },
      };
      await storage.write(
        key: kGradeSnapshotStorageKey,
        value: jsonEncode(baseline),
      );

      // Case A: SSO/login failure (error string does NOT mention "成绩")
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = false;
            return ['无法登录统一身份认证: TimeoutException'];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );
      expect(sentNotifications, isEmpty);
      expect(await storage.read(key: 'gpa'), equals('4.5'));
      expect(await storage.read(key: 'gradedCourseCount'), equals('1'));
      expect(
        jsonDecode((await storage.read(key: kGradeSnapshotStorageKey))!)['grades'],
        hasLength(1),
      );

      // Case B: Grade network failure even after login
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = true;
            return [null, null, null, '成绩 SocketException: closed', null, null, null];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );
      expect(sentNotifications, isEmpty);

      // Case C: Server returns 200 with empty transcript unexpectedly
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = true;
            self.lastUpdateTimeGrade = DateTime.now().add(
              const Duration(seconds: 1),
            );
            return [null, null, null, null, null, null, null];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );
      expect(sentNotifications, isEmpty);
      expect(
        jsonDecode((await storage.read(key: kGradeSnapshotStorageKey))!)['grades'],
        hasLength(1),
      );
    },
  );

  test(
    'migration initializes baseline silently, then real grade release sends specific course & score on grade channel',
    () async {
      const storage = FlutterSecureStorage();
      final g1 = _makeGrade(
        id: '(2026-2027-1)-MATH101-1',
        name: '微积分(甲)Ⅰ',
        original: '92',
        fivePoint: 4.5,
        credit: 5.0,
      );
      final gPending = _makeGrade(
        id: '(2026-2027-1)-CS102-1',
        name: '程序设计',
        original: '待录',
        fivePoint: 0.0,
        credit: 3.0,
      );

      // 1. Upgrade from older version (no gradeSnapshot_v1 yet): silent baseline
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = true;
            self.gpa = [4.5, 4.1, 4.0, 92];
            self.grades = {
              'MATH101': [g1],
              'CS102': [gPending],
            };
            self.lastUpdateTimeGrade = DateTime.now().add(
              const Duration(seconds: 1),
            );
            return [null, null, null, null, null, null, null];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );
      expect(sentNotifications, isEmpty);
      expect(await storage.read(key: kGradeSnapshotStorageKey), isNotNull);

      // 2. Identical refresh: still zero notifications
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = true;
            self.gpa = [4.5, 4.1, 4.0, 92];
            self.grades = {
              'MATH101': [g1],
              'CS102': [gPending],
            };
            self.lastUpdateTimeGrade = DateTime.now().add(
              const Duration(seconds: 1),
            );
            return [null, null, null, null, null, null, null];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );
      expect(sentNotifications, isEmpty);

      // 3. Single newly released grade: CS102 changes from 待录 to 89
      final gReleased = _makeGrade(
        id: '(2026-2027-1)-CS102-1',
        name: '程序设计',
        original: '89',
        fivePoint: 4.2,
        credit: 3.0,
      );
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = true;
            self.gpa = [4.39, 4.06, 4.0, 90.8];
            self.grades = {
              'MATH101': [g1],
              'CS102': [gReleased],
            };
            self.lastUpdateTimeGrade = DateTime.now().add(
              const Duration(seconds: 1),
            );
            return [null, null, null, null, null, null, null];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );

      expect(sentNotifications, hasLength(1));
      expect(sentNotifications.first.channel, equals(AelNotificationChannel.grade));
      expect(sentNotifications.first.title, contains('程序设计'));
      expect(sentNotifications.first.text, contains('89'));
      expect(sentNotifications.first.text, contains('4.2'));

      // 4. Multiple newly released grades together
      sentNotifications.clear();
      final g2 = _makeGrade(
        id: '(2026-2027-1)-MATH102-1',
        name: '线性代数(甲)',
        original: '95',
        fivePoint: 5.0,
        credit: 3.5,
      );
      final g3 = _makeGrade(
        id: '(2026-2027-1)-ENG101-1',
        name: '大学英语Ⅲ',
        original: '87',
        fivePoint: 3.9,
        credit: 2.0,
      );
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = true;
            self.gpa = [4.55, 4.12, 4.0, 91.2];
            self.grades = {
              'MATH101': [g1],
              'CS102': [gReleased],
              'MATH102': [g2],
              'ENG101': [g3],
            };
            self.lastUpdateTimeGrade = DateTime.now().add(
              const Duration(seconds: 1),
            );
            return [null, null, null, null, null, null, null];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );

      expect(sentNotifications, hasLength(1));
      expect(sentNotifications.first.title, equals('有 2 门新出分课程'));
      expect(sentNotifications.first.text, contains('线性代数（甲） 95'));
      expect(sentNotifications.first.text, contains('大学英语Ⅲ 87'));

      // 5. Account switch resets baseline silently without spamming new user's historical grades
      sentNotifications.clear();
      await storage.write(key: 'username', value: '3240100002');
      await refreshScholar(
        scholarBuilder: () => _FakeScholar(
          refreshBehavior: (self) async {
            self.isLogan = true;
            self.grades = {
              'MATH101': [g1],
              'MATH102': [g2],
            };
            self.lastUpdateTimeGrade = DateTime.now().add(
              const Duration(seconds: 1),
            );
            return [null, null, null, null, null, null, null];
          },
        ),
        sendNotification: captureNotify,
        skipExamReminder: true,
      );
      expect(sentNotifications, isEmpty);
    },
  );
}
