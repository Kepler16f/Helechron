import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:celechron/model/course.dart';
import 'package:celechron/model/period.dart';
import 'package:celechron/model/session.dart';
import 'package:celechron/services/file_download_share_helper.dart';
import 'package:celechron/services/secure_storage_service.dart';
import 'package:celechron/services/zhiyun_service.dart';
import 'package:hive/hive.dart';

void main() {
  group('智云主页时间匹配', () {
    final start = DateTime(2026, 12, 15, 8);
    final period = Period(
      startTime: start,
      endTime: start.add(const Duration(minutes: 95)),
      summary: '微积分（甲）Ⅰ',
    );
    final course = Course.fromGrsSession(
      Session.empty()
        ..name = period.summary
        ..teacher = '李老师'
        ..id = 'LOCAL_MATH'
        ..time = [1, 2],
    );

    Map<String, dynamic> row(
      DateTime date,
      String id, {
      String? name,
      String? teacher,
    }) => {
      'course_id': id,
      'sub_id': '2$id',
      'course_title': name ?? '主页别名',
      if (teacher != null) 'teacher': teacher,
      'start_at': date.millisecondsSinceEpoch ~/ 1000,
      'end_at': date.add(const Duration(minutes: 90)).millisecondsSinceEpoch,
      'status': '6',
    };

    Map<String, dynamic>? pick(List<Map<String, dynamic>> rows) =>
        ZhiyunService.matchHomeSession(
          course: course,
          period: period,
          sessions: rows,
        );

    test('主页仅用时间戳分组，别名、无课程名均可匹配，不把 sub_id 当作课程号', () {
      for (final stamp in [
        start.millisecondsSinceEpoch,
        start.millisecondsSinceEpoch ~/ 1000,
      ]) {
        final rows = ZhiyunService.homeScheduleItems({
          'data': {
            'list': {
              '$stamp': {
                'course': [
                  {'course_id': 86957, 'id': 2009484, 'status': 6},
                ],
              },
            },
          },
        });
        final match = pick(rows);
        expect(match?['course_id'], '86957');
        expect(match?['sub_id'], '2009484');
      }
    });

    test('同名预制课和同日错时课不能替代本次排课，允许连堂与时间微调', () {
      final other = [
        row(DateTime(2027, 3, 16, 8), '90001', name: course.name),
        row(DateTime(2026, 12, 15, 14), '90002', name: course.name),
        row(
          start.subtract(const Duration(minutes: 90)),
          '90003',
          name: course.name,
        ),
      ];
      expect(pick(other), isNull);
      final near = row(start.add(const Duration(minutes: 6)), '85000');
      expect(pick([...other, near]), near);
      expect(pick([near, ...other.reversed]), near);
      expect(
        pick([
          row(start.add(const Duration(minutes: 50)), '85001')
            ..['end_at'] = period.endTime.millisecondsSinceEpoch,
        ]),
        isNotNull,
      );
      expect(
        pick([
          row(start.add(const Duration(minutes: 16)), '85002')
            ..remove('end_at'),
        ]),
        isNull,
      );
    });

    test('同一时段按课名、教师消歧，无法区分则拒绝猜测，重复记录不算冲突', () {
      final a = row(start, '80001', name: course.name);
      final b = row(start, '80002', name: course.name);
      expect(pick([a, b]), isNull);
      expect(
        pick([
          a,
          {...a},
        ]),
        a,
      );
      expect(
        pick([
          a,
          {...b, 'teacher': '李老师'},
        ])?['course_id'],
        '80002',
      );
      expect(pick([a, row(start, '80003')]), a);
      expect(
        pick([
          {...a, 'show': 'no'},
        ]),
        isNull,
      );
    });

    test('详情命中主页就直接返回该课节，不使用旧 ID、预制课或同名搜索', () async {
      final tmp = Directory.systemTemp.createTempSync('home_course_test_');
      Hive.init(tmp.path);
      final box = await Hive.openBox('dbOptions');
      addTearDown(() async {
        ZhiyunService.clearCacheSync();
        await box.close();
        await Hive.deleteFromDisk();
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      await box.put('zhiyun_cache_schema_v', 4);
      await box.put('zhiyun_cid_LOCAL_MATH', '99999');
      await box.put(
        'zhiyun_my_courses',
        jsonEncode([
          {
            'course_title': course.name,
            'course_id': '99999',
            'term_name': '2026-2027学年春夏学期',
          },
        ]),
      );
      await box.put('zhiyun_my_sessions', jsonEncode([row(start, '85555')]));
      Future<ZhiyunReplayInfo?> lookup(List<Map<String, dynamic>>? rows) =>
          ZhiyunService.getLessonReplay(
            course: course,
            period: period,
            loadDay: (date) async {
              expect(date, start);
              return rows;
            },
          );
      final match = await lookup([row(start, '87777')]);
      expect(match?.courseId, '87777');
      expect(match?.subId, '287777');
      expect(match?.hasReplay, isTrue);
      expect((await lookup([]))?.courseId, isNull);
      expect(
        (await lookup([row(start, '88001'), row(start, '88002')]))?.courseId,
        isNull,
      );
      expect((await lookup(null))?.courseId, '85555');
      final offline = await ZhiyunService.resolveHomeSession(
        course: course,
        period: period,
        loadDay: (_) async => throw const SocketException('离线'),
      );
      expect(offline?['course_id'], '85555');
      await box.put('zhiyun_unbind_LOCAL_MATH', true);
      expect(
        await ZhiyunService.resolveHomeSession(
          course: course,
          period: period,
          loadDay: (_) => throw StateError('不应刷新'),
        ),
        isNull,
      );
      await box.delete('zhiyun_unbind_LOCAL_MATH');
      await box.put('zhiyun_manual_cid_LOCAL_MATH', '88000');
      expect(
        (await ZhiyunService.resolveHomeSession(
          course: course,
          period: period,
          loadDay: (_) => throw StateError('不应刷新'),
        ))?['course_id'],
        '88000',
      );
    });

    test('同课程多平行教室按教室与拆分教师精准消歧，无法区分时降级课程级而非误判未匹配', () {
      final eveningStart = DateTime(2026, 12, 10, 18, 50);
      final writingPeriod = Period(
        startTime: eveningStart,
        endTime: eveningStart.add(const Duration(minutes: 95)),
        summary: '大学写作——写作·自然',
        location: '紫金港北1-116',
      );
      final writingCourse = Course.fromGrsSession(
        Session.empty()
          ..name = '大学写作——写作·自然'
          ..teacher = '金立/洪峥怡'
          ..location = '紫金港北1-116'
          ..time = [11, 12],
      );
      final startSec = eveningStart.millisecondsSinceEpoch ~/ 1000;
      final endSec =
          eveningStart.add(const Duration(minutes: 95)).millisecondsSinceEpoch ~/
          1000;
      final fiveRooms = [
        {
          'course_id': '88016',
          'sub_id': '2007951',
          'course_title': '大学写作——写作·自然',
          'lecturer_name': '其他教师A',
          'room_name': '紫金港西1-201',
          'start_at': startSec,
          'end_at': endSec,
          'status': '6',
        },
        {
          'course_id': '88016',
          'sub_id': '2007955',
          'course_title': '大学写作——写作·自然',
          'lecturer_name': '洪峥怡',
          'room_name': '北1-116(多媒体)',
          'start_at': startSec,
          'end_at': endSec,
          'status': '6',
        },
        {
          'course_id': '88016',
          'sub_id': '2007958',
          'course_title': '大学写作——写作·自然',
          'lecturer_name': '洪峥怡',
          'room_name': '北1-408',
          'start_at': startSec,
          'end_at': endSec,
          'status': '6',
        },
      ];

      // 1. 教室 + 拆分教师共同锁定精确课节 sub_id=2007955
      final pinned = ZhiyunService.matchHomeSession(
        course: writingCourse,
        period: writingPeriod,
        sessions: fiveRooms,
      );
      expect(pinned?['course_id'], equals('88016'));
      expect(pinned?['sub_id'], equals('2007955'));

      // 2. 即使缺失教室与教师提示，只要并列项同属 course_id=88016，仍返回课程级匹配且不猜测 sub_id
      final genericPeriod = Period(
        startTime: eveningStart,
        endTime: eveningStart.add(const Duration(minutes: 95)),
        summary: '大学写作——写作·自然',
        location: '',
      );
      final genericCourse = Course.fromGrsSession(
        Session.empty()
          ..name = '大学写作——写作·自然'
          ..teacher = ''
          ..time = [11, 12],
      );
      final courseLevel = ZhiyunService.matchHomeSession(
        course: genericCourse,
        period: genericPeriod,
        sessions: fiveRooms,
      );
      expect(courseLevel?['course_id'], equals('88016'));
      expect(courseLevel?['sub_id'], isNull);
    });

    test('parseSetCookieHeaders 容错非标 SameSite 并正确隔离 JWTUser 与签名 _token，day URI 绝不拼接 date=', () {
      const sampleJwt = 'eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.payload123.sig456';
      final yiiToken =
          'abcdef0123456789${Uri.encodeComponent('a:2:{i:0;s:6:"_token";i:1;s:${sampleJwt.length}:"$sampleJwt";}')}';
      final rawHeaders = [
        'JWTUser=%7B%22id%22%3A123%2C%22account%22%3A%22demo%22%7D; path=/; domain=.zju.edu.cn; SameSite=',
        '_token=$yiiToken; path=/; domain=.zju.edu.cn; HttpOnly; SameSite=none',
        'login_cmc_id=9988; path=/; SameSite=InvalidValue',
      ];

      final cookies = ZhiyunService.parseSetCookieHeaders(rawHeaders);
      expect(cookies, hasLength(3));
      expect(cookies[0].name, equals('JWTUser'));
      expect(cookies[1].name, equals('_token'));
      expect(cookies[2].name, equals('login_cmc_id'));

      // JWTUser 为 JSON 用户元数据，绝不能被当作 Bearer Token
      expect(
        ZhiyunService.extractZhiyunTokenFromCookieValue(
          cookies[0].name,
          cookies[0].value,
        ),
        isNull,
      );
      expect(
        ZhiyunService.sanitizeZhiyunToken('{"id":123,"account":"demo"}'),
        isNull,
      );
      // 签名 _token 能正确解包出纯 JWT
      expect(
        ZhiyunService.extractZhiyunTokenFromCookieValue(
          cookies[1].name,
          cookies[1].value,
        ),
        equals(sampleJwt),
      );

      // get-my-course-day 查询地址绝不包含会被服务端忽略并返回当天课表的 date= 参数
      final uris = ZhiyunService.buildHomeDayUris(DateTime(2026, 12, 15, 8, 0));
      expect(uris, isNotEmpty);
      for (final uri in uris) {
        expect(uri.queryParameters.containsKey('day'), isTrue);
        expect(uri.queryParameters.containsKey('date'), isFalse);
      }
    });
  });

  group('ZhiyunService 课程名称与回放匹配逻辑测试', () {
    test('课程名称归一化测试', () {
      expect(ZhiyunService.normalizeCourseName('微积分（甲）Ⅰ(01)'), equals('微积分甲1'));
      expect(ZhiyunService.normalizeCourseName('微积分(乙)Ⅱ'), equals('微积分乙2'));
      expect(ZhiyunService.normalizeCourseName('线性代数Ⅰ(H)'), equals('线性代数1'));
      expect(ZhiyunService.normalizeCourseName('大学英语(3)'), equals('大学英语3'));
      expect(ZhiyunService.normalizeCourseName('大学英语（三）'), equals('大学英语3'));
      expect(ZhiyunService.normalizeCourseName('大学英语Ⅲ'), equals('大学英语3'));
      expect(
        ZhiyunService.normalizeCourseName('面向对象程序设计（Python）'),
        equals('面向对象程序设计python'),
      );
      expect(ZhiyunService.normalizeCourseName('微积分（甲）Ⅰ (冬)'), equals('微积分甲1'));
      expect(
        ZhiyunService.normalizeCourseName('离散数学 (2026-2027秋冬)'),
        equals('离散数学'),
      );
    });

    test('秋冬/春夏跨学期与冬学期课程智能匹配', () {
      expect(ZhiyunService.matchesCourseName('微积分（甲）Ⅰ', '微积分(甲)Ⅰ (冬)'), isTrue);
      expect(ZhiyunService.matchesCourseName('微积分(甲)Ⅰ (冬)', '微积分（甲）Ⅰ'), isTrue);
      expect(
        ZhiyunService.matchesCourseName('微积分（甲）Ⅰ', '微积分（甲）Ⅰ (2026-2027秋冬)'),
        isTrue,
      );
      expect(ZhiyunService.matchesCourseName('离散数学', '离散数学 (冬学期)'), isTrue);
      expect(ZhiyunService.matchesCourseName('大学物理', '大学物理 (后半学期)'), isTrue);
      expect(ZhiyunService.matchesCourseName('大学英语(3)', '大学英语Ⅲ (秋冬)'), isTrue);
    });

    test('智云秒级与毫秒级时间戳解析兼容性测试', () {
      final secDt = ZhiyunService.parseZhiyunTimestamp(1731229200);
      final msDt = ZhiyunService.parseZhiyunTimestamp(1731229200000);
      expect(secDt, isNotNull);
      expect(msDt, isNotNull);
      expect(
        secDt!.millisecondsSinceEpoch,
        equals(msDt!.millisecondsSinceEpoch),
      );
      expect(secDt.year, equals(2024));
    });

    test('Python 课程智能模糊匹配', () {
      expect(
        ZhiyunService.matchesCourseName('面向对象程序设计(Python)', 'Python程序设计'),
        isTrue,
      );
      expect(
        ZhiyunService.matchesCourseName('Python程序设计', '面向对象程序设计(Python)'),
        isTrue,
      );
      expect(
        ZhiyunService.matchesCourseName('程序设计基础(Python)', 'Python程序设计'),
        isTrue,
      );
      expect(
        ZhiyunService.matchesCourseName('面向对象程序设计(Python)', '面向对象程序设计'),
        isTrue,
      );
    });

    test('大学英语分级匹配与防串级', () {
      // 相同级别匹配（支持罗马数字、阿拉伯数字、中文数字）
      expect(ZhiyunService.matchesCourseName('大学英语(3)', '大学英语Ⅲ'), isTrue);
      expect(ZhiyunService.matchesCourseName('大学英语(3)', '大学英语（三）'), isTrue);
      expect(ZhiyunService.matchesCourseName('大学英语(3)', '大学英语3'), isTrue);
      expect(ZhiyunService.matchesCourseName('大学英语(3)', '通用学术英语(3)'), isTrue);

      // 不同级别严格区分，不应串级
      expect(ZhiyunService.matchesCourseName('大学英语(3)', '大学英语(4)'), isFalse);
      expect(ZhiyunService.matchesCourseName('大学英语(1)', '大学英语(2)'), isFalse);
    });

    test('微积分与线性代数智能匹配', () {
      expect(ZhiyunService.matchesCourseName('微积分(甲)Ⅰ', '微积分'), isTrue);
      expect(ZhiyunService.matchesCourseName('线性代数(乙)', '线性代数'), isTrue);
      expect(ZhiyunService.matchesCourseName('线性代数', '线性代数(乙)'), isTrue);
    });

    test('核心课程名称提取与模式修饰去除', () {
      expect(ZhiyunService.extractCoreCourseName('军事理论(网络)'), equals('军事理论'));
      expect(ZhiyunService.extractCoreCourseName('军事理论（01班）'), equals('军事理论'));
      expect(
        ZhiyunService.extractCoreCourseName('大学英语(双语)(02)'),
        equals('大学英语'),
      );
      expect(ZhiyunService.extractCoreCourseName('微积分(MOOC)'), equals('微积分'));
      expect(ZhiyunService.extractCoreCourseName('线性代数(线上)'), equals('线性代数'));
    });

    test('军事理论与通识理论课程智能匹配', () {
      expect(ZhiyunService.matchesCourseName('军事理论(网络)', '军事理论'), isTrue);
      expect(ZhiyunService.matchesCourseName('军事理论', '军事理论(网络)'), isTrue);
      expect(ZhiyunService.matchesCourseName('军事理论（01班）', '军事理论'), isTrue);
      expect(ZhiyunService.matchesCourseName('思想道德与法治(01)', '思想道德与法治'), isTrue);
    });

    test('非录播课程自动识别与过滤', () {
      expect(ZhiyunService.isRecordableCourse('身体素质课(01)'), isFalse);
      expect(ZhiyunService.isRecordableCourse('大学体育(乒乓球)'), isFalse);
      expect(ZhiyunService.isRecordableCourse('体质健康测试'), isFalse);
      expect(ZhiyunService.isRecordableCourse('金工实习'), isFalse);
      expect(ZhiyunService.isRecordableCourse('形式与政策'), isFalse);
      expect(ZhiyunService.isRecordableCourse('军训'), isFalse);
      expect(ZhiyunService.isRecordableCourse('军事技能'), isFalse);
      expect(ZhiyunService.isRecordableCourse('军事理论'), isTrue);
      expect(ZhiyunService.isRecordableCourse('军事理论(网络)'), isTrue);
      expect(ZhiyunService.isRecordableCourse('毛泽东思想和中国特色社会主义理论体系概论'), isTrue);
      expect(ZhiyunService.isRecordableCourse('思想道德与法治'), isTrue);
      expect(ZhiyunService.isRecordableCourse('微积分(甲)Ⅰ'), isTrue);
      expect(ZhiyunService.isRecordableCourse('线性代数(乙)'), isTrue);
      expect(ZhiyunService.isRecordableCourse('面向对象程序设计(Python)'), isTrue);
    });

    test('课程ID与链接提取支持', () {
      expect(ZhiyunService.extractCourseId('85940'), equals('85940'));
      expect(
        ZhiyunService.extractCourseId(
          'https://classroom.zju.edu.cn/livingroom?course_id=85940&sub_id=1973989&tenant_code=112',
        ),
        equals('85940'),
      );
      expect(
        ZhiyunService.extractCourseId(
          'https://classroom.zju.edu.cn/coursedetail/86957?tenant_code=112',
        ),
        equals('86957'),
      );
      expect(
        ZhiyunService.extractCourseId(
          'https://classroom.zju.edu.cn/detail/85941',
        ),
        equals('85941'),
      );
      expect(ZhiyunService.extractCourseId('?cid=86957'), equals('86957'));
    });
  });

  group('ZhiyunService 直播与回放状态精准区分测试', () {
    test('status=1 普通已发布课节绝不误判为正在直播', () {
      final now = DateTime.now();
      final pastStart = now.subtract(const Duration(days: 3, hours: 2));
      final pastEnd = now.subtract(const Duration(days: 3));
      final item = <String, dynamic>{
        'sub_id': '1973989',
        'title': '第1讲 绪论',
        'status': '1',
        'start_at': (pastStart.millisecondsSinceEpoch ~/ 1000).toString(),
        'end_at': (pastEnd.millisecondsSinceEpoch ~/ 1000).toString(),
        'playback': 'https://cdn.example.com/replay.m3u8',
      };
      expect(ZhiyunService.checkIsLive(item: item), isFalse);
      expect(ZhiyunService.checkHasReplay(item: item), isTrue);
    });

    test('没有时间窗且仅 status=1 且非直播标签时不误判为直播', () {
      final item = <String, dynamic>{
        'sub_id': '1973990',
        'title': '普通课节',
        'status': '1',
      };
      expect(ZhiyunService.checkIsLive(item: item), isFalse);
    });

    test('服务端 status=2 或 status_label=直播 且未过时间窗时正确识别为直播', () {
      final now = DateTime.now();
      final item = <String, dynamic>{
        'sub_id': '1973991',
        'title': '正在上课',
        'status': '2',
        'status_label': '直播',
        'start_at':
            (now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
        'end_at':
            (now.add(const Duration(minutes: 40)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
      };
      expect(ZhiyunService.checkIsLive(item: item), isTrue);
      expect(ZhiyunService.checkHasReplay(item: item), isFalse);
    });

    test('status=3/4 或含回放/已结束标识绝不判定为直播', () {
      final now = DateTime.now();
      final item = <String, dynamic>{
        'sub_id': '1973992',
        'title': '已转回放',
        'status': '3',
        'status_label': '回放',
        'start_at':
            (now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
        'end_at':
            (now.add(const Duration(minutes: 40)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
        'playback': {'m3u8': 'https://cdn.example.com/live_end.m3u8'},
      };
      expect(ZhiyunService.checkIsLive(item: item), isFalse);
      expect(ZhiyunService.checkHasReplay(item: item), isTrue);
    });

    test('无 playback 且含实时 live_url 的直播课节正确识别为直播而非回放', () {
      final now = DateTime.now();
      final item = <String, dynamic>{
        'sub_id': '1973993',
        'title': '第8讲 实时授课',
        'status': '2',
        'live_url': 'https://live.example.com/live/stream.m3u8',
        'start_at':
            (now.subtract(const Duration(minutes: 15)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
        'end_at':
            (now.add(const Duration(minutes: 30)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
      };
      expect(ZhiyunService.checkIsLive(item: item), isTrue);
      expect(ZhiyunService.checkHasReplay(item: item), isFalse);
    });

    test('sub_status=2 与 class_begin/course_begin 字段可正确识别正在直播并匹配当节', () {
      final now = DateTime.now();
      final candidateBegin = now.subtract(const Duration(minutes: 15));
      final classBegin =
          candidateBegin.year == now.year &&
              candidateBegin.month == now.month &&
              candidateBegin.day == now.day
          ? candidateBegin
          : DateTime(now.year, now.month, now.day, 0, 0, 1);
      final liveItem = <String, dynamic>{
        'sub_id': '2026001',
        'title': '第9讲 实时直播',
        'sub_status': '2',
        'class_begin': (classBegin.millisecondsSinceEpoch ~/ 1000).toString(),
        'class_end':
            (now.add(const Duration(minutes: 30)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
      };
      final futureItem = <String, dynamic>{
        'sub_id': '2026099',
        'title': '下学期预排课节',
        'sub_status': '1',
        'course_begin':
            (now.add(const Duration(days: 7)).millisecondsSinceEpoch ~/ 1000)
                .toString(),
      };
      expect(ZhiyunService.checkIsLive(item: liveItem), isTrue);
      expect(ZhiyunService.checkIsLive(item: futureItem), isFalse);

      final matched = ZhiyunService.findBestMatchingCatalogueItem(
        catalogue: [futureItem, liveItem],
        targetDate: now,
      );
      expect(matched?['sub_id'], equals('2026001'));
    });

    test('处于上课时间段但无直播信号或未录制回放时不按时间偷懒误判', () {
      final now = DateTime.now();
      final scheduledItem = <String, dynamic>{
        'sub_id': '2026123',
        'title': '未开启直播的排课',
        'status': '1',
        'start_at':
            (now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
        'end_at':
            (now.add(const Duration(minutes: 40)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
      };
      expect(ZhiyunService.checkIsLive(item: null, targetDate: now), isFalse);
      expect(
        ZhiyunService.checkIsLive(item: scheduledItem, targetDate: now),
        isFalse,
      );

      final pastNoReplay = <String, dynamic>{
        'sub_id': '2026124',
        'title': '没有录播的往期课节',
        'status': '1',
        'playback': '',
        'start_at':
            (now.subtract(const Duration(hours: 4)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
        'end_at':
            (now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch ~/
                    1000)
                .toString(),
      };
      expect(
        ZhiyunService.checkHasReplay(item: pastNoReplay, targetDate: now),
        isFalse,
      );
    });

    test('PHP 序列化 _token Cookie 与网页播放器 token Query 拼接正确', () {
      const token = 'eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.payload.sig';
      final encoded = ZhiyunService.buildPhpSerializedTokenCookie(token);
      final decoded = Uri.decodeComponent(encoded);
      expect(
        decoded,
        equals('a:2:{i:0;s:6:"_token";i:1;s:${token.length}:"$token";}'),
      );

      final appended = ZhiyunService.appendTokenToUrl(
        'https://livingroom.cmc.zju.edu.cn/living?course_id=85940&sub_id=1973989',
        token,
      );
      expect(appended, contains('&token='));
      expect(appended, contains(Uri.encodeComponent(token)));

      final refreshed = ZhiyunService.appendTokenToUrl(
        'https://livingroom.cmc.zju.edu.cn/living?token=stale_token',
        token,
      );
      final refreshedUri = Uri.parse(refreshed);
      expect(refreshedUri.queryParameters['token'], equals(token));
      expect(refreshedUri.queryParameters['tenant_code'], equals('112'));

      final signed = ZhiyunService.signPlayUrl(
        'https://live.cmc.zju.edu.cn/live/stream.m3u8',
        isLive: true,
      );
      expect(Uri.parse(signed).queryParameters['clientUUID'], isNotEmpty);
    });
  });

  group('ZhiyunService 秋/冬学期同门课程分流与下架链接防护测试', () {
    Course makeCourse({
      required String id,
      required String name,
      String teacher = '张老师',
      required bool firstHalf,
      required bool secondHalf,
    }) {
      final session = Session.fromJson({
        'id': '$id-1',
        'name': name,
        'teacher': teacher,
        'confirmed': true,
        'firstHalf': firstHalf,
        'secondHalf': secondHalf,
        'oddWeek': true,
        'evenWeek': true,
        'day': 1,
        'time': [1, 2],
        'location': '紫金港',
      });
      return Course.fromGrsSession(session)..id = id;
    }

    test(
      '无 sub_id 时 buildCourseLivingroomUrl 必须跳转 /coursedetail 避免 /livingroom 报课程已下架',
      () {
        expect(
          ZhiyunService.buildCourseLivingroomUrl('85940'),
          equals(
            'https://classroom.zju.edu.cn/coursedetail?course_id=85940&tenant_code=112',
          ),
        );
        expect(
          ZhiyunService.buildCourseLivingroomUrl('85940', subId: ''),
          equals(
            'https://classroom.zju.edu.cn/coursedetail?course_id=85940&tenant_code=112',
          ),
        );
        expect(
          ZhiyunService.buildCourseLivingroomUrl('85940', subId: '1973989'),
          equals(
            'https://classroom.zju.edu.cn/livingroom?course_id=85940&sub_id=1973989&tenant_code=112',
          ),
        );
      },
    );

    test('inferSemesterHint 与 scoreSemesterMatch 精准区分纯秋、纯冬及秋冬分期课程', () {
      final autumnCourse = makeCourse(
        id: '(2026-2027-1)-061B0010-001',
        name: '程序设计基础',
        firstHalf: true,
        secondHalf: false,
      );
      final winterCourse = makeCourse(
        id: '(2026-2027-1)-061B0010-002',
        name: '程序设计基础',
        firstHalf: false,
        secondHalf: true,
      );
      final fullCourse = makeCourse(
        id: '(2026-2027-1)-061B0010-003',
        name: '微积分(甲)Ⅰ',
        firstHalf: true,
        secondHalf: true,
      );

      final autumnHint = ZhiyunService.inferSemesterHint(course: autumnCourse);
      expect(autumnHint.academicYearStart, equals(2026));
      expect(autumnHint.halfTag, equals('autumn'));
      expect(
        autumnHint.preferredYearMonths,
        containsAll(['2026-09', '2026-10']),
      );
      expect(autumnHint.preferredYearMonths, isNot(contains('2026-11')));

      final winterHint = ZhiyunService.inferSemesterHint(course: winterCourse);
      expect(winterHint.halfTag, equals('winter'));
      expect(
        winterHint.preferredYearMonths,
        containsAll(['2026-11', '2026-12', '2027-01']),
      );

      final septHint = ZhiyunService.inferSemesterHint(
        course: fullCourse,
        targetDate: DateTime(2026, 9, 20),
      );
      expect(septHint.halfTag, equals('autumn'));
      expect(septHint.exactYearMonth, equals('2026-09'));

      // 即使处于 11 月（冬学期），查询纯秋课程也必须秋分高于冬且冬/旧课/已下架课为负分
      final scoreAutumnForAutumn = ZhiyunService.scoreSemesterMatch(
        autumnHint,
        title: '程序设计基础(秋)',
        termName: '2026-2027学年秋学期',
        activeMonths: ['2026-9', '2026-10'],
        nowForTiebreak: DateTime(2026, 11, 12),
      );
      final scoreWinterForAutumn = ZhiyunService.scoreSemesterMatch(
        autumnHint,
        title: '程序设计基础(冬)',
        termName: '2026-2027学年冬学期',
        activeMonths: ['2026-11', '2026-12'],
        nowForTiebreak: DateTime(2026, 11, 12),
      );
      final score2023ForAutumn = ZhiyunService.scoreSemesterMatch(
        autumnHint,
        title: '程序设计基础',
        termName: '2023-2024学年秋学期',
      );
      final scoreOffShelf = ZhiyunService.scoreSemesterMatch(
        autumnHint,
        title: '程序设计基础(秋)',
        termName: '2026-2027学年秋学期',
        meta: {'publish': 2, 'show': 'no'},
      );

      expect(scoreAutumnForAutumn, greaterThan(0));
      expect(scoreWinterForAutumn, lessThan(0));
      expect(score2023ForAutumn, lessThan(0));
      expect(scoreOffShelf, lessThan(0));
    });

    test('isCatalogueMismatchedWithHint 不以超过45天误杀9月秋学期课程，但拦截下架与错学期目录', () {
      final autumnCourse = makeCourse(
        id: '(2026-2027-1)-061B0010-001',
        name: '大学计算机基础',
        firstHalf: true,
        secondHalf: false,
      );
      final autumnHint = ZhiyunService.inferSemesterHint(course: autumnCourse);

      final septLessons = [
        {
          'sub_id': '101',
          'start_at':
              (DateTime(2026, 9, 15, 8, 0).millisecondsSinceEpoch ~/ 1000)
                  .toString(),
        },
        {
          'sub_id': '102',
          'start_at':
              (DateTime(2026, 9, 22, 8, 0).millisecondsSinceEpoch ~/ 1000)
                  .toString(),
        },
      ];
      // 9月课程虽距11月12日超过45天，但完全匹配2026秋，不应判定为失效
      expect(
        ZhiyunService.isCatalogueMismatchedWithHint(
          septLessons,
          autumnHint,
          meta: {'publish': '1', 'show': 'yes', 'term_name': '2026-2027学年秋学期'},
        ),
        isFalse,
      );

      // 已下架课程必须拦截
      expect(
        ZhiyunService.isCatalogueMismatchedWithHint(
          septLessons,
          autumnHint,
          meta: {'publish': '2', 'show': 'no'},
        ),
        isTrue,
      );

      // 历史学年课程目录（2023秋）与2026秋冲突，必须拦截
      final old2023Lessons = [
        {
          'sub_id': '99',
          'start_at':
              (DateTime(2023, 9, 15, 8, 0).millisecondsSinceEpoch ~/ 1000)
                  .toString(),
        },
      ];
      expect(
        ZhiyunService.isCatalogueMismatchedWithHint(old2023Lessons, autumnHint),
        isTrue,
      );
    });

    test(
      'extractSubItemsFromResponse 从 get-my-course-day 保留各自的 course_id 防混课',
      () {
        final decoded = {
          'code': 0,
          'list': [
            {
              'id': '85001',
              'sub_id': '1900001',
              'title': '第1讲 面向对象',
              'start_at': '1789440000',
            },
            {
              'id': '85002',
              'sub_id': '1900002',
              'title': '其他同时段课程',
              'start_at': '1789440000',
            },
          ],
        };
        final extracted = ZhiyunService.extractSubItemsFromResponse(decoded);
        expect(extracted, hasLength(2));
        expect(extracted[0]['course_id'], equals('85001'));
        expect(extracted[0]['sub_id'], equals('1900001'));
        expect(extracted[1]['course_id'], equals('85002'));
        expect(extracted[1]['sub_id'], equals('1900002'));
      },
    );

    test('Hive 实测：秋冬同名同老师课程同时在列时按学期/日期精确分流且最近观看互不覆盖', () async {
      final tmpDir = Directory.systemTemp.createTempSync('zhiyun_match_test_');
      Hive.init(tmpDir.path);
      final box = await Hive.openBox('dbOptions');
      addTearDown(() async {
        ZhiyunService.clearCacheSync();
        await box.close();
        await Hive.deleteFromDisk();
        if (tmpDir.existsSync()) {
          tmpDir.deleteSync(recursive: true);
        }
      });

      await box.put('zhiyun_cache_schema_v', 2);
      await box.put(
        'zhiyun_my_courses',
        jsonEncode([
          {
            'course_id': '85001',
            'course_title': '程序设计专题(秋)',
            'teacher': '李老师',
            'term_name': '2026-2027学年秋学期',
            'active_months': ['2026-09', '2026-10'],
          },
          {
            'course_id': '85002',
            'course_title': '程序设计专题(冬)',
            'teacher': '李老师',
            'term_name': '2026-2027学年冬学期',
            'active_months': ['2026-11', '2026-12'],
          },
        ]),
      );

      final autumnCourse = makeCourse(
        id: '(2026-2027-1)-CS101-A',
        name: '程序设计专题',
        teacher: '李老师',
        firstHalf: true,
        secondHalf: false,
      );
      final winterCourse = makeCourse(
        id: '(2026-2027-1)-CS101-W',
        name: '程序设计专题',
        teacher: '李老师',
        firstHalf: false,
        secondHalf: true,
      );

      expect(
        ZhiyunService.getKnownCourseId(
          autumnCourse.name,
          courseCode: autumnCourse.id,
          teacher: autumnCourse.teacher,
          course: autumnCourse,
        ),
        equals('85001'),
      );
      expect(
        ZhiyunService.getKnownCourseId(
          winterCourse.name,
          courseCode: winterCourse.id,
          teacher: winterCourse.teacher,
          course: winterCourse,
        ),
        equals('85002'),
      );

      // 无名后缀的分段课程，按 targetDate 月份也能切分
      await box.put(
        'zhiyun_my_courses',
        jsonEncode([
          {
            'course_id': '86001',
            'course_title': '高等数学',
            'teacher': '王老师',
            'active_months': ['2026-09', '2026-10'],
          },
          {
            'course_id': '86002',
            'course_title': '高等数学',
            'teacher': '王老师',
            'active_months': ['2026-11', '2026-12'],
          },
        ]),
      );
      ZhiyunService.clearCacheSync();

      final sharedCourse = makeCourse(
        id: '(2026-2027-1)-MATH101-01',
        name: '高等数学',
        teacher: '王老师',
        firstHalf: true,
        secondHalf: true,
      );
      expect(
        ZhiyunService.getKnownCourseId(
          sharedCourse.name,
          courseCode: sharedCourse.id,
          teacher: sharedCourse.teacher,
          course: sharedCourse,
          targetDate: DateTime(2026, 9, 18),
        ),
        equals('86001'),
      );
      expect(
        ZhiyunService.getKnownCourseId(
          sharedCourse.name,
          courseCode: sharedCourse.id,
          teacher: sharedCourse.teacher,
          course: sharedCourse,
          targetDate: DateTime(2026, 11, 12),
        ),
        equals('86002'),
      );

      // 验证断点播放记录按 courseCode/scopeKey 隔离不串档
      await ZhiyunService.saveLastWatchedReplay(
        courseName: '程序设计专题',
        lessonTitle: '第1讲（秋）',
        livingroomUrl:
            'https://classroom.zju.edu.cn/livingroom?course_id=85001&sub_id=1001&tenant_code=112',
        courseId: '85001',
        subId: '1001',
        courseCode: autumnCourse.id,
        scopeKey: '2026_autumn',
      );
      await ZhiyunService.saveLastWatchedReplay(
        courseName: '程序设计专题',
        lessonTitle: '第8讲（冬）',
        livingroomUrl:
            'https://classroom.zju.edu.cn/livingroom?course_id=85002&sub_id=2001&tenant_code=112',
        courseId: '85002',
        subId: '2001',
        courseCode: winterCourse.id,
        scopeKey: '2026_winter',
      );

      final lastAutumn = ZhiyunService.getLastWatchedReplay(
        courseName: '程序设计专题',
        courseCode: autumnCourse.id,
        scopeKey: '2026_autumn',
      );
      final lastWinter = ZhiyunService.getLastWatchedReplay(
        courseName: '程序设计专题',
        courseCode: winterCourse.id,
        scopeKey: '2026_winter',
      );
      expect(lastAutumn?['courseId'], equals('85001'));
      expect(lastAutumn?['lessonTitle'], equals('第1讲（秋）'));
      expect(lastWinter?['courseId'], equals('85002'));
      expect(lastWinter?['lessonTitle'], equals('第8讲（冬）'));
    });

    test('ZDBK 无选课课号课程(id/session.id 为 null)支持春夏秋冬短学期精准区分', () async {
      Course makeNullIdCourse({
        required String name,
        required bool firstHalf,
        required bool secondHalf,
      }) {
        final session = Session.fromJson({
          'id': null,
          'name': name,
          'teacher': '陈老师',
          'confirmed': true,
          'firstHalf': firstHalf,
          'secondHalf': secondHalf,
          'oddWeek': true,
          'evenWeek': true,
          'day': 2,
          'time': [3, 4],
          'location': '玉泉',
        });
        return Course.fromGrsSession(session)..id = null;
      }

      final springNull = makeNullIdCourse(
        name: '数值分析',
        firstHalf: true,
        secondHalf: false,
      );
      final summerNull = makeNullIdCourse(
        name: '数值分析',
        firstHalf: false,
        secondHalf: true,
      );

      final springHint = ZhiyunService.inferSemesterHint(
        course: springNull,
        semesterName: '2025-2026春夏',
        preferredHalfTag: 'spring',
      );
      final summerHint = ZhiyunService.inferSemesterHint(
        course: summerNull,
        semesterName: '2025-2026春夏',
        preferredHalfTag: 'summer',
      );

      expect(springHint.academicYearStart, equals(2025));
      expect(springHint.halfTag, equals('spring'));
      expect(springHint.scopeKey, equals('2025_spring'));
      expect(summerHint.academicYearStart, equals(2025));
      expect(summerHint.halfTag, equals('summer'));
      expect(summerHint.scopeKey, equals('2025_summer'));

      await ZhiyunService.saveCourseId(
        '数值分析',
        '96001',
        course: springNull,
        semesterName: '2025-2026春夏',
        preferredHalfTag: 'spring',
      );
      await ZhiyunService.saveCourseId(
        '数值分析',
        '96002',
        course: summerNull,
        semesterName: '2025-2026春夏',
        preferredHalfTag: 'summer',
      );

      expect(
        ZhiyunService.getKnownCourseId(
          '数值分析',
          course: springNull,
          semesterName: '2025-2026春夏',
          preferredHalfTag: 'spring',
        ),
        equals('96001'),
      );
      expect(
        ZhiyunService.getKnownCourseId(
          '数值分析',
          course: summerNull,
          semesterName: '2025-2026春夏',
          preferredHalfTag: 'summer',
        ),
        equals('96002'),
      );
    });

    test('跨半学期/短学期边界日期防护：单半学期标记不被11月/2月/8月课表溢出日期覆盖', () {
      final pureAutumn = makeCourse(
        id: '(2026-2027-1)-PHY101-01',
        name: '大学物理',
        firstHalf: true,
        secondHalf: false,
      );
      final autumnSpillHint = ZhiyunService.inferSemesterHint(
        course: pureAutumn,
        semesterName: '2026-2027秋冬',
        targetDate: DateTime(2026, 11, 2),
      );
      expect(autumnSpillHint.halfTag, equals('autumn'));
      expect(autumnSpillHint.scopeKey, equals('2026_autumn'));

      final pureSpring = makeCourse(
        id: '(2025-2026-2)-PHY102-01',
        name: '大学物理Ⅱ',
        firstHalf: true,
        secondHalf: false,
      );
      final springFebHint = ZhiyunService.inferSemesterHint(
        course: pureSpring,
        semesterName: '2025-2026春夏',
        targetDate: DateTime(2026, 2, 20),
      );
      expect(springFebHint.academicYearStart, equals(2025));
      expect(springFebHint.halfTag, equals('spring'));
      expect(springFebHint.scopeKey, equals('2025_spring'));

      final summerShortTerm = makeCourse(
        id: '(2025-2026-2)-PRACT101-01',
        name: '工程实践',
        firstHalf: false,
        secondHalf: true,
      );
      final summerAugHint = ZhiyunService.inferSemesterHint(
        course: summerShortTerm,
        semesterName: '2025-2026春夏',
        targetDate: DateTime(2026, 8, 5),
      );
      expect(summerAugHint.academicYearStart, equals(2025));
      expect(summerAugHint.halfTag, equals('summer'));
      expect(summerAugHint.scopeKey, equals('2025_summer'));
    });

    test('filterGeneratedResourceCandidates 严格过滤未来课节与未录制课节并按时间正序去重', () {
      final now = DateTime(2026, 11, 19, 12, 0);
      int sec(DateTime dt) => dt.millisecondsSinceEpoch ~/ 1000;

      final catalogue = <Map<String, dynamic>>[
        // 未来课节（即使错误带了状态也不得放行）
        {
          'sub_id': 'future_1',
          'title': '第12讲 未来排课',
          'status': '1',
          'start_at': sec(now.add(const Duration(days: 3))).toString(),
        },
        {
          'sub_id': 'future_2',
          'title': '第11讲 稍后开课',
          'status': '4',
          'start_at': sec(now.add(const Duration(hours: 2))).toString(),
        },
        // 往期未录制课节（无回放信号且 status=1）
        {
          'sub_id': 'past_unrecorded',
          'title': '第2讲 国庆放假未录制',
          'status': '1',
          'playback': '',
          'start_at': sec(now.subtract(const Duration(days: 14))).toString(),
        },
        // 往期已生成回放课节（乱序 + 重复 sub_id）
        {
          'sub_id': 'past_replay_2',
          'title': '第5讲 已录播（较晚）',
          'sub_status': '6',
          'start_at': sec(now.subtract(const Duration(days: 2))).toString(),
        },
        {
          'sub_id': 'past_replay_1',
          'title': '第1讲 占位重复项',
          'status': '1',
          'start_at': sec(now.subtract(const Duration(days: 21))).toString(),
        },
        {
          'sub_id': 'past_replay_1',
          'title': '第1讲 已录播（最早）',
          'status': '4',
          'playback': 'https://example.com/replay1.m3u8',
          'start_at': sec(now.subtract(const Duration(days: 21))).toString(),
        },
      ];

      final filtered = ZhiyunService.filterGeneratedResourceCandidates(
        catalogue,
        now: now,
      );
      expect(
        filtered.map((e) => e['sub_id']).toList(),
        equals(['past_replay_1', 'past_replay_2']),
      );
      expect(filtered.first['title'], equals('第1讲 已录播（最早）'));
    });
  });

  group('FileDownloadShareHelper 文件命名、MIME 推断与目录展示测试', () {
    test('sanitizeFileName 清理非法路径字符且保留空名回退', () {
      expect(
        FileDownloadShareHelper.sanitizeFileName('高等数学:第1讲/导数*?.txt'),
        equals('高等数学_第1讲_导数__.txt'),
      );
      expect(
        FileDownloadShareHelper.sanitizeFileName('  \r\n  '),
        equals('helechron_export'),
      );
    });

    test('resolveFinalFileName 支持自定义改名并自动保留原扩展名', () {
      expect(
        FileDownloadShareHelper.resolveFinalFileName(
          '第1讲笔记',
          defaultFileName: '微积分_语音字幕.txt',
        ),
        equals('第1讲笔记.txt'),
      );
      expect(
        FileDownloadShareHelper.resolveFinalFileName(
          'custom_name.md',
          defaultFileName: '微积分_语音字幕.txt',
        ),
        equals('custom_name.md'),
      );
      expect(
        FileDownloadShareHelper.resolveFinalFileName(
          '   ',
          defaultFileName: '课件.pdf',
        ),
        equals('课件.pdf'),
      );
      expect(
        FileDownloadShareHelper.resolveFinalFileName(
          '高数甲',
          defaultFileName: '微积分',
          preserveExtension: false,
        ),
        equals('高数甲'),
      );
    });

    test('inferMimeType 准确识别字幕、压缩包、文档与图片格式', () {
      expect(
        FileDownloadShareHelper.inferMimeType('a.TXT'),
        equals('text/plain'),
      );
      expect(
        FileDownloadShareHelper.inferMimeType('ppt.zip'),
        equals('application/zip'),
      );
      expect(
        FileDownloadShareHelper.inferMimeType('handout.pdf'),
        equals('application/pdf'),
      );
      expect(
        FileDownloadShareHelper.inferMimeType('slide.JPG'),
        equals('image/jpeg'),
      );
      expect(
        FileDownloadShareHelper.inferMimeType('diagram.png'),
        equals('image/png'),
      );
      expect(
        FileDownloadShareHelper.inferMimeType('unknown.bin'),
        equals('application/octet-stream'),
      );
    });

    test('formatDirShort 简化默认目录及长路径展示', () {
      expect(FileDownloadShareHelper.formatDirShort(''), equals('默认课件目录'));
      expect(
        FileDownloadShareHelper.formatDirShort('/data/app/courseware'),
        equals('默认课件目录 (courseware)'),
      );
      const longPath =
          '/storage/Users/currentUser/Download/VeryLongCoursewareFolderName';
      final shortened = FileDownloadShareHelper.formatDirShort(longPath);
      expect(shortened.startsWith('...'), isTrue);
      expect(shortened.length, equals(36));
    });
  });

  group('ZhiyunService 直播直连流签名保护与当日课节结构解析测试', () {
    test('livepgc 与 auth_key 自签名直播流绝不被注入 clientUUID 或 t 参数', () {
      const liveHls =
          'https://livepgc.cmc.zju.edu.cn/pgc/30210987.m3u8?auth_key=1795499999-0-0-abcdef1234567890';
      expect(ZhiyunService.isSelfSignedLiveCdnUrl(liveHls), isTrue);
      expect(ZhiyunService.signPlayUrl(liveHls, isLive: true), equals(liveHls));

      const replayMp4 = 'https://vod.cmc.zju.edu.cn/record/lesson_01.mp4';
      expect(ZhiyunService.isSelfSignedLiveCdnUrl(replayMp4), isFalse);
      expect(
        ZhiyunService.signPlayUrl(replayMp4, isLive: false),
        contains('clientUUID='),
      );
    });

    test(
      'get-my-course-day 按时段时间戳分组的 list 与 final_sub_setting 准确提取 sub_id',
      () {
        final now = DateTime.now();
        final beginSec =
            now.subtract(const Duration(minutes: 15)).millisecondsSinceEpoch ~/
            1000;
        final endSec =
            now.add(const Duration(minutes: 75)).millisecondsSinceEpoch ~/ 1000;
        final dayPayload = {
          'code': 0,
          'list': {
            '$beginSec': {
              'course': [
                {
                  'course_id': '85940',
                  'sub_id': '1928374',
                  'sub_title': '第12讲 多元微分',
                  'course_begin': beginSec,
                  'course_over': endSec,
                  'live_status': '2',
                  'sub_status': '2',
                  'multi_type': 'course_live',
                },
              ],
            },
          },
        };
        final items = ZhiyunService.extractSubItemsFromResponse(dayPayload);
        expect(items, hasLength(1));
        expect(items.first['course_id'], equals('85940'));
        expect(items.first['sub_id'], equals('1928374'));
        expect(ZhiyunService.checkIsLive(item: items.first), isTrue);

        final searchLivePayload = {
          'code': 0,
          'list': [
            {
              'id': '85940',
              'course_id': '85940',
              'title': '微积分（甲）Ⅰ',
              'final_sub_setting': {'id': '1928888', 'sub_status': '2'},
            },
          ],
        };
        final liveRows = ZhiyunService.extractSubItemsFromResponse(
          searchLivePayload,
        );
        expect(liveRows, hasLength(1));
        expect(liveRows.first['course_id'], equals('85940'));
        expect(liveRows.first['sub_id'], equals('1928888'));
        expect(ZhiyunService.checkIsLive(item: liveRows.first), isTrue);

        // 课程级排课记录（仅含课程 id、无 sub_id）绝不能将 course_id 误填充为 sub_id
        final unstartedMonthCoursePayload = {
          'code': 0,
          'list': [
            {
              'course': [
                {
                  'id': '86957',
                  'title': 'Python程序设计',
                  'realname': '沈睿',
                  'course_begin': beginSec,
                  'course_over': endSec,
                },
              ],
            },
          ],
        };
        final monthItems = ZhiyunService.extractSubItemsFromResponse(
          unstartedMonthCoursePayload,
        );
        expect(monthItems, hasLength(1));
        expect(monthItems.first['course_id'], equals('86957'));
        expect(monthItems.first['sub_id'], isNull);

        final cookieHeader = ZhiyunService.buildZhiyunCookieHeader('jwt_demo');
        expect(cookieHeader, contains('_token='));
        expect(cookieHeader, contains('token=jwt_demo'));
        expect(cookieHeader, contains('tenant_code=112'));
      },
    );

    test(
      'get-course-detail 新版扁平 sub_list 数组、auto_chapter origin_sub_list 与嵌套字典全兼容解析',
      () {
        // 1. auto_chapter=false: sub_list 本身为数组（含 chapter 头与课节项）
        final flatDetailData = {
          'id': '85940',
          'title': '线性代数（甲）',
          'auto_chapter': false,
          'sub_list': [
            {'id': 'chap_1', 'type': 'chapter', 'title': '第一章'},
            {
              'id': '1973989',
              'type': 'course_live',
              'title': '2026-12-07 第3-5节',
              'sub_status': '6',
              'start_at': '1796608500',
            },
            {
              'id': '1973990',
              'type': 'video',
              'title': '补充录播课',
              'start_at': '1796694900',
            },
            {
              'id': 'chap_2',
              'type': 'chapter',
              'title': '第二章',
              'children': [
                {
                  'id': '1973991',
                  'type': 'course_live',
                  'title': '2026-12-14 第3-5节',
                  'sub_content':
                      '{"save_playback":{"contents":"https://vod.cmc.zju.edu.cn/a.m3u8"}}',
                  'start_at': '1797213300',
                },
              ],
            },
          ],
        };
        final flatList = ZhiyunService.extractCatalogueItemsFromDetailData(
          flatDetailData,
          knownCourseId: '85940',
        );
        expect(flatList, hasLength(3));
        expect(
          flatList.map((e) => e['sub_id']),
          containsAll(['1973989', '1973990', '1973991']),
        );
        expect(ZhiyunService.checkHasReplay(item: flatList[0]), isTrue);
        expect(ZhiyunService.checkHasReplay(item: flatList[1]), isTrue);
        expect(ZhiyunService.checkHasReplay(item: flatList[2]), isTrue);

        // 2. auto_chapter=true: origin_sub_list 为课节数组 + sub_list 为嵌套年月周字典，按 sub_id 去重合并
        final autoChapterData = {
          'id': '85940',
          'auto_chapter': true,
          'origin_sub_list': [
            {'id': 'chap_0', 'type': 'chapter', 'title': '章节头'},
            {
              'id': '2001001',
              'type': 'course_live',
              'title': '2026-12-10 第1-2节',
              'start_at': '1796860800',
            },
          ],
          'sub_list': {
            '2026': {
              '12': {
                '2': [
                  {
                    'sub_id': '2001001',
                    'sub_status': '6',
                    'title': '2026-12-10 第1-2节',
                    'start_at': '1796860800',
                  },
                ],
              },
            },
          },
        };
        final mergedList = ZhiyunService.extractCatalogueItemsFromDetailData(
          autoChapterData,
          knownCourseId: '85940',
        );
        expect(mergedList, hasLength(1));
        expect(mergedList.first['sub_id'], equals('2001001'));
        expect(mergedList.first['sub_status'], equals('6'));
        expect(ZhiyunService.checkHasReplay(item: mergedList.first), isTrue);

        // 3. 显式 show=no 下架课节与空 save_playback 绝不误判为有回放
        expect(
          ZhiyunService.checkHasReplay(
            item: {'sub_id': '9', 'sub_status': '6', 'show': 'no'},
          ),
          isFalse,
        );
        expect(
          ZhiyunService.checkHasReplay(
            item: {'sub_id': '10', 'save_playback': <String, dynamic>{}},
          ),
          isFalse,
        );
      },
    );

    test('中文 preferredHalfTag 归一化与秋冬整学期课程含当月课节防误杀测试', () {
      final hintWinterCn = ZhiyunService.inferSemesterHint(
        courseName: '线性代数（甲）',
        semesterName: '2026-2027秋冬',
        preferredHalfTag: '冬',
      );
      expect(hintWinterCn.halfTag, equals('winter'));
      expect(hintWinterCn.preferredYearMonths, contains('2026-12'));
      expect(
        ZhiyunService.scoreSemesterMatch(
          hintWinterCn,
          title: '线性代数（甲）',
          termName: '2026-2027学年冬学期',
          activeMonths: ['2026-11', '2026-12'],
        ),
        greaterThan(0),
      );

      // 秋冬全学期课在智云仅标注“秋学期”，但目录真实包含 12 月课节时不得被误判为学期冲突
      final fullTermWinterDateHint = ZhiyunService.inferSemesterHint(
        courseName: '微积分（甲）Ⅰ',
        semesterName: '2026-2027秋冬',
        targetDate: DateTime(2026, 12, 14, 10, 0),
      );
      final decCatalogue = [
        {
          'sub_id': '301',
          'start_at':
              (DateTime(2026, 9, 21, 10, 0).millisecondsSinceEpoch ~/ 1000)
                  .toString(),
        },
        {
          'sub_id': '302',
          'start_at':
              (DateTime(2026, 10, 19, 10, 0).millisecondsSinceEpoch ~/ 1000)
                  .toString(),
        },
        {
          'sub_id': '303',
          'start_at':
              (DateTime(2026, 12, 14, 10, 0).millisecondsSinceEpoch ~/ 1000)
                  .toString(),
        },
      ];
      expect(
        ZhiyunService.isCatalogueMismatchedWithHint(
          decCatalogue,
          fullTermWinterDateHint,
          meta: {'publish': '1', 'show': 'yes', 'term_name': '秋学期'},
        ),
        isFalse,
      );
    });

    test(
      '真实智云 get-course-detail 含 lecturer_name 的课节（微积分（甲）Ⅰ course_id=86957 sub_id=2009484）完整保留 sub_id 并精准匹配第1-2节回放',
      () {
        final realDetailData = {
          'id': '86957',
          'title': '微积分（甲）Ⅰ',
          'realname': '测试教师',
          'auto_chapter': true,
          'origin_sub_list': [
            {
              'id': '2009484',
              'sub_title': '2026-12-15第1-2节',
              'lecturer_name': '测试教师',
              'type': 'course_live',
              'sub_status': '6',
              'class_begin': '0',
            },
            {
              'id': '2009650',
              'sub_title': '2026-12-15第6-7节',
              'lecturer_name': '测试教师',
              'type': 'course_live',
              'sub_status': '6',
              'class_begin': '0',
            },
          ],
          'capList': [
            {
              'id': 'cap_root',
              'type': 'chapter',
              'title': '第十二周',
              'child': [
                {
                  'id': 'cap_sub',
                  'type': 'chapter',
                  'title': '周二课节',
                  'child': [
                    {
                      'id': '2009999',
                      'sub_title': '2026-12-16第3-4节',
                      'lecturer_name': '测试教师',
                      'type': 'course_live',
                      'sub_status': '6',
                    },
                  ],
                },
              ],
            },
          ],
        };

        final list = ZhiyunService.extractCatalogueItemsFromDetailData(
          realDetailData,
          knownCourseId: '86957',
        );
        expect(list, hasLength(3));
        expect(
          list.map((e) => e['sub_id']),
          containsAll(['2009484', '2009650', '2009999']),
        );
        for (final item in list) {
          expect(ZhiyunService.checkHasReplay(item: item), isTrue);
          expect(ZhiyunService.checkIsLive(item: item), isFalse);
        }

        final morningPeriod = Period(
          uid: 'calc-20261215-12',
          fromUid: '86957',
          type: PeriodType.classes,
          summary: '微积分（甲）Ⅰ',
          description: '第1-2节',
          startTime: DateTime(2026, 12, 15, 8, 0),
          endTime: DateTime(2026, 12, 15, 9, 35),
        );
        final matchedMorning = ZhiyunService.findBestMatchingCatalogueItem(
          catalogue: list,
          targetDate: DateTime(2026, 12, 15, 8, 0),
          period: morningPeriod,
        );
        expect(matchedMorning?['sub_id'], equals('2009484'));
        expect(
          ZhiyunService.buildLivingroomUrl(
            '86957',
            matchedMorning!['sub_id'].toString(),
          ),
          equals(
            'https://classroom.zju.edu.cn/livingroom?course_id=86957&sub_id=2009484&tenant_code=112',
          ),
        );

        final afternoonPeriod = Period(
          uid: 'calc-20261215-67',
          fromUid: '86957',
          type: PeriodType.classes,
          summary: '微积分（甲）Ⅰ',
          description: '第6-7节',
          startTime: DateTime(2026, 12, 15, 13, 25),
          endTime: DateTime(2026, 12, 15, 15, 0),
        );
        final matchedAfternoon = ZhiyunService.findBestMatchingCatalogueItem(
          catalogue: list,
          targetDate: DateTime(2026, 12, 15, 13, 25),
          period: afternoonPeriod,
        );
        expect(matchedAfternoon?['sub_id'], equals('2009650'));
      },
    );

    test(
      'v2/course/catalogue 与 get-my-course-day 返回 status=6（无 sub_status）且 title 为课程名、sub_title 为节次时准确识别回放与 sub_id',
      () {
        final dayPayload = {
          'code': 0,
          'list': {
            '1797292800': {
              'course': [
                {
                  'id': '2009484',
                  'course_id': '86957',
                  'title': '微积分（甲）Ⅰ',
                  'sub_title': '2026-12-15第1-2节',
                  'lecturer_name': '测试教师',
                  'status': '6',
                },
              ],
            },
          },
        };
        final extracted = ZhiyunService.extractSubItemsFromResponse(dayPayload);
        expect(extracted, hasLength(1));
        expect(extracted.first['course_id'], equals('86957'));
        expect(extracted.first['sub_id'], equals('2009484'));
        expect(ZhiyunService.checkHasReplay(item: extracted.first), isTrue);
        expect(ZhiyunService.checkIsLive(item: extracted.first), isFalse);

        final matched = ZhiyunService.findBestMatchingCatalogueItem(
          catalogue: extracted,
          targetDate: DateTime(2026, 12, 15, 8, 0),
        );
        expect(matched?['sub_id'], equals('2009484'));
      },
    );

    test('Yii2 空 _token 占位 Cookie 严格拦截，有效签名 _token 正常解包，ASCII 罗马数字课程序号精准匹配', () {
      const emptyYiiCookie =
          'caa68fb34bf0992978d8e71a92817392bc1f73c76511c4896605b4086420d266a%3A2%3A%7Bi%3A0%3Bs%3A6%3A%22_token%22%3Bi%3A1%3Bs%3A0%3A%22%22%3B%7D';
      expect(ZhiyunService.isEmptyYiiTokenCookie(emptyYiiCookie), isTrue);
      expect(ZhiyunService.sanitizeZhiyunToken(emptyYiiCookie), isNull);
      expect(
        ZhiyunService.extractZhiyunTokenFromCookieValue(
          '_token',
          emptyYiiCookie,
        ),
        isNull,
      );

      const realJwt = 'eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.valid_payload.sig';
      final validSignedYiiCookie =
          '99887766554433221100aabbccddeeff99887766554433221100aabbccddeeff${Uri.encodeComponent('a:2:{i:0;s:6:"_token";i:1;s:${realJwt.length}:"$realJwt";}')}';
      expect(
        ZhiyunService.isEmptyYiiTokenCookie(validSignedYiiCookie),
        isFalse,
      );
      expect(
        ZhiyunService.extractZhiyunTokenFromCookieValue(
          '_token',
          validSignedYiiCookie,
        ),
        equals(realJwt),
      );

      expect(
        ZhiyunService.matchesCourseName('微积分（甲）I', '微积分（甲）Ⅰ'),
        isTrue,
      );
      expect(
        ZhiyunService.matchesCourseName('微积分（甲）I', '微积分（甲）Ⅱ'),
        isFalse,
      );
      expect(
        ZhiyunService.matchesCourseName('大学物理（乙）II', '大学物理(乙)Ⅱ'),
        isTrue,
      );
    });

    test(
      'FlutterSecureStorage 桌面加密 Box 并发读写单飞串行化与 0 字节损坏文件自愈测试',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'helechron_secure_store_test_',
        );
        try {
          Hive.init(tempDir.path);
          final testCipher = HiveAesCipher(List<int>.filled(32, 0x5A));

          // 模拟历史并发竞争遗留的 0 字节损坏 celechron_secure_store_enc.hive
          // 以及回退明文 Box 中的旧凭据，验证打开时自动修复并迁移加密落盘
          final legacyPlainBox = await Hive.openBox<String>(
            'celechron_secure_store',
          );
          await legacyPlainBox.put('username', '3240100000');
          await legacyPlainBox.close();

          final corruptedFile = File(
            '${tempDir.path}${Platform.pathSeparator}celechron_secure_store_enc.hive',
          );
          await corruptedFile.writeAsBytes(const <int>[], flush: true);

          FlutterSecureStorage.disableMockForTesting(desktopCipher: testCipher);
          const storage = FlutterSecureStorage();

          // 并发触发多次读写，验证 _openingBoxFuture 单飞保护不会发生锁冲突或 0 字节截断
          await Future.wait([
            storage.write(key: 'username', value: '3240108888'),
            storage.write(key: 'password', value: 'test_secret_pwd'),
          ]);

          final results = await Future.wait([
            storage.read(key: 'username'),
            storage.read(key: 'password'),
          ]);
          expect(results[0], equals('3240108888'));
          expect(results[1], equals('test_secret_pwd'));
          expect(await corruptedFile.length(), greaterThan(0));
        } finally {
          await Hive.close();
          FlutterSecureStorage.setMockInitialValues({});
          try {
            await tempDir.delete(recursive: true);
          } catch (_) {}
        }
      },
    );
  });
}
