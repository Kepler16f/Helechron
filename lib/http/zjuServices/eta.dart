import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:celechron/model/semester.dart';
import 'package:celechron/model/session.dart';
import 'exceptions.dart';
import 'response_utils.dart';

/// 浙江大学“三全育人”学生综合信息平台（ETA，eta.zju.edu.cn）服务接口
/// 用于从学工系统调取学生个人信息、主修专业、学院及学籍数据
class Eta {
  static const String etaCasService = "https://eta.zju.edu.cn/";
  static const String etaBaseUrl = "https://eta.zju.edu.cn";

  /// 缓存的会话 Cookies（JSESSIONID, SESSION, route 等）
  static List<Cookie> _cachedCookies = [];
  static HttpClient? _owner;
  static DateTime? _cookiesTimestamp;

  /// 清除登录凭据
  static void clearSession() {
    _cachedCookies = [];
    _owner = null;
    _cookiesTimestamp = null;
  }

  /// 使用统一身份认证凭据获取 ETA 会话 Cookies (JSESSIONID, SESSION 等)
  static Future<List<Cookie>> login(
      HttpClient httpClient, Cookie? iPlanetDirectoryPro) async {
    if (iPlanetDirectoryPro == null) {
      throw AuthenticationExpiredException("ETA 平台：统一身份认证凭据无效");
    }

    // 检查缓存的 Session 是否在 5 分钟内且有效
    if (!identical(_owner, httpClient)) clearSession();
    if (_cachedCookies.isNotEmpty &&
        _cookiesTimestamp != null &&
        DateTime.now().difference(_cookiesTimestamp!).inMinutes < 5) {
      return _cachedCookies;
    }

    final services = [
      "https://eta.zju.edu.cn/",
      "https://eta.zju.edu.cn/zftal-xgxt-web/student/xtgl/index/check.zf",
    ];

    for (final srv in services) {
      try {
        final List<Cookie> cookies = [];
        final serviceUri = Uri.parse(
            "https://zjuam.zju.edu.cn/cas/login?service=${Uri.encodeComponent(srv)}");

        final request = await httpClient.getUrl(serviceUri).timeout(
            const Duration(seconds: 8),
            onTimeout: () => throw requestTimeout());
        request.followRedirects = false;
        request.cookies.add(iPlanetDirectoryPro);
        final response = await request.close().timeout(const Duration(seconds: 8),
            onTimeout: () => throw requestTimeout());

        var stLocation = response.headers.value(HttpHeaders.locationHeader);
        if (!response.isRedirect || stLocation == null) {
          await response.drain();
          continue;
        }

        if (stLocation.startsWith("http://")) {
          stLocation = stLocation.replaceFirst("http://", "https://");
        }

        await response.drain();
        var currentUri = Uri.parse(stLocation);
        if (currentUri.origin != etaBaseUrl) continue;
        var req = await httpClient.getUrl(currentUri).timeout(
            const Duration(seconds: 8),
            onTimeout: () => throw requestTimeout());
        req.followRedirects = false;
        var resp = await req.close().timeout(const Duration(seconds: 8),
            onTimeout: () => throw requestTimeout());

        cookies.addAll(resp.cookies);

        for (var redirectCount = 0; redirectCount < 5; redirectCount++) {
          final loc = resp.headers.value(HttpHeaders.locationHeader);
          if (resp.isRedirect && loc != null) {
            await resp.drain();
            var nextLoc = loc;
            if (nextLoc.startsWith("http://")) {
              nextLoc = nextLoc.replaceFirst("http://", "https://");
            }
            currentUri = currentUri.resolve(nextLoc);
            if (currentUri.origin != etaBaseUrl) {
              throw const FormatException("ETA 站外跳转");
            }
            req = await httpClient.getUrl(currentUri).timeout(
                const Duration(seconds: 8),
                onTimeout: () => throw requestTimeout());
            req.followRedirects = false;
            req.cookies.addAll(cookies);
            resp = await req.close().timeout(const Duration(seconds: 8),
                onTimeout: () => throw requestTimeout());
            cookies.addAll(resp.cookies);
          } else {
            break;
          }
        }

        await resp.drain();

        if (cookies.isNotEmpty) {
          _owner = httpClient;
          _cachedCookies = cookies;
          _cookiesTimestamp = DateTime.now();
          return _cachedCookies;
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('尝试 ETA CAS 服务 $srv 失败: $e');
        }
      }
    }

    throw ExceptionWithMessage("ETA 登录无法获取有效会话 Cookie");
  }

  /// 学生首页「课表」：按返回的学期键查询，不从学号或数组位置推导学期。
  static Future<Map<String, List<Session>>> getTimetables(
    HttpClient client,
    Cookie? sso, {
    required String studentId,
    required Set<String> semesters,
  }) async {
    if (sso == null || studentId.isEmpty || semesters.isEmpty) return {};
    final cookies = await login(client, sso);
    Future<dynamic> get(String method, [String? term]) async {
      final uri = Uri.https(
        'eta.zju.edu.cn',
        '/zftal-xgxt-web/student/xtgl/index/$method.zf',
        {'xh': studentId, if (term != null) 'xnxq': term},
      );
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.cookies.addAll(cookies);
      request.headers
        ..set(HttpHeaders.refererHeader, '$etaBaseUrl/index/student')
        ..set(HttpHeaders.acceptHeader, 'application/json')
        ..set('X-Requested-With', 'XMLHttpRequest');
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      final body = await readResponseBody(response, context: 'ETA 个人课表');
      if (response.statusCode != 200 || !body.trimLeft().startsWith('{')) {
        throw const FormatException('ETA 课表未返回 JSON');
      }
      final payload = asStringMap(jsonDecode(body));
      if (asInt(payload?['code']) != 0) {
        throw const FormatException('ETA 课表不可用');
      }
      return payload?['data'];
    }

    final terms = asDynamicList(await get('getXnList')) ?? const [];
    final result = <String, List<Session>>{};
    for (final entry in terms) {
      final term = asStringMap(entry);
      final key = asString(term?['xnxq'])?.trim();
      if (term == null || key == null || key.isEmpty) continue;
      final name = semesterName(term);
      if (name == null || !semesters.contains(name)) continue;
      final label = asString(term['label']) ?? '';
      Map<String, dynamic>? data;
      try {
        data = asStringMap(await get('getTableKcb', key));
      } catch (_) {
        // 某个预排学期尚未开放时保留之前已读取的本学期数据。
        continue;
      }
      if (data == null ||
          (data['xh'] != null && asString(data['xh']) != studentId) ||
          (data['xnxq'] != null && asString(data['xnxq']) != key)) {
        continue;
      }
      final sessions = parseTimetable(data['kbList'], name, label: label);
      if (sessions.isNotEmpty) {
        result.putIfAbsent(name, () => []).addAll(sessions);
      }
    }
    return result;
  }

  static String? semesterName(Map<String, dynamic> term) {
    final label = '${term['label'] ?? ''} ${term['xnxq'] ?? ''}';
    final year = RegExp(r'(20\d{2})\s*[-~—至/]\s*(20\d{2})').firstMatch(label);
    if (year == null || int.parse(year[2]!) != int.parse(year[1]!) + 1) {
      return null;
    }
    final first = RegExp(r'秋|冬|第[一1]学期').hasMatch(label);
    final second = RegExp(r'春|夏|第[二2]学期').hasMatch(label);
    if (first && second) return null;
    final code = RegExp(
      r'^20\d{2}-20\d{2}-([12])$',
    ).firstMatch(asString(term['xnxq']) ?? '');
    final season = first
        ? '秋冬'
        : second
        ? '春夏'
        : code == null
        ? null
        : code[1] == '1'
        ? '秋冬'
        : '春夏';
    return season == null ? null : '${year[1]}-${year[2]}$season';
  }

  /// kbList[星期] -> 时段(ksj 起始节、ks 节数) -> ke[]；同一时段可有多门。
  static List<Session> parseTimetable(
    dynamic grid,
    String semester, {
    String label = '',
  }) {
    final result = <Session>[];
    final seasons = semester.endsWith('秋冬') ? '秋冬' : '春夏';
    for (var day = 1; day <= 7; day++) {
      final slots = grid is Map
          ? grid['$day'] ?? grid[day]
          : grid is List && grid.length > day
          ? grid[day]
          : null;
      for (final slot in asDynamicList(slots) ?? const []) {
        if (slot is! Map) continue;
        final start = asInt(slot['ksj']);
        final count = asInt(slot['ks']);
        if (start == null ||
            count == null ||
            start < 1 ||
            count < 1 ||
            start + count > 14) {
          continue;
        }
        for (final item in asDynamicList(slot['ke']) ?? const []) {
          if (item is! Map) continue;
          final name = asString(item['kcmc'])?.trim();
          if (name == null || name.isEmpty) continue;
          final time = asString(item['sksj']) ?? '';
          final halves = RegExp(r'[春夏秋冬]').hasMatch(time) ? time : label;
          final tagged = RegExp(r'[春夏秋冬]').hasMatch(halves);
          final first = !tagged || halves.contains(seasons[0]);
          final second = !tagged || halves.contains(seasons[1]);
          if (!first && !second) continue;
          final parity = '$time ${slot['dsz'] ?? ''}'.trim();
          final oddOnly = RegExp(r'单周|单$|odd$').hasMatch(parity);
          final evenOnly = RegExp(r'双周|双$|even$').hasMatch(parity);
          final room = asString(item['jsmc'])?.trim();
          final credit = asDouble(item['xf']);
          result.add(
            Session.empty()
              ..name = name.replaceAll('(', '（').replaceAll(')', '）')
              ..teacher = asString(item['rkjs'])?.trim() ?? ''
              ..location = room == null || room.isEmpty ? null : room
              ..dayOfWeek = day
              ..time = List.generate(count, (index) => start + index)
              ..firstHalf = first
              ..secondHalf = second
              ..oddWeek = !evenOnly || oddOnly
              ..evenWeek = !oddOnly || evenOnly
              ..credit = credit != null && credit.isFinite && credit > 0
                  ? credit
                  : null,
          );
        }
      }
    }
    return result;
  }

  static bool missing(String? value) => Semester.missingTimetableField(value);

  static bool needsTimetable(Semester sem) =>
      sem.sessions.isEmpty ||
      sem.courses.values.any(
        (course) =>
            course.sessions.isEmpty ||
            missing(course.teacher) ||
            course.sessions.any(
              (s) =>
                  missing(s.teacher) ||
                  missing(s.location) ||
                  (!s.firstHalf && !s.secondHalf),
            ),
      );

  /// 只补缺。正常教务名单中已没有的课可能已经退选，不因 ETA 更新延迟重新添加。
  static int supplement(
    Semester sem,
    String key,
    List<Session> backup, {
    bool primaryFailed = false,
  }) {
    final allowNew = primaryFailed || sem.sessions.isEmpty;
    final unscheduled = sem.courses.values
        .where((c) => c.sessions.isEmpty)
        .toSet();
    var changed = 0;
    for (final s in backup) {
      final course = sem.courses['$key${s.name}'];
      if (course == null && !allowNew) continue;
      final existing =
          course?.sessions
              .where(
                (e) =>
                    e.dayOfWeek == s.dayOfWeek &&
                    e.time.any(s.time.contains) &&
                    ((e.oddWeek && s.oddWeek) || (e.evenWeek && s.evenWeek)) &&
                    ((!e.firstHalf && !e.secondHalf) ||
                        (e.firstHalf && s.firstHalf) ||
                        (e.secondHalf && s.secondHalf)),
              )
              .toList() ??
          [];
      if (existing.length > 1) continue;
      if (existing.isNotEmpty) {
        final old = existing.single;
        var updated = false;
        if (missing(old.teacher) && !missing(s.teacher)) {
          old.teacher = s.teacher;
          updated = true;
        }
        if (missing(old.location) && !missing(s.location)) {
          old.location = s.location;
          updated = true;
        }
        if (!old.firstHalf && !old.secondHalf) {
          old.firstHalf = s.firstHalf;
          old.secondHalf = s.secondHalf;
          updated = true;
        }
        if (updated) changed++;
      } else if (allowNew || unscheduled.contains(course)) {
        sem.addSession(s, key);
        changed++;
      }
      final merged = sem.courses['$key${s.name}'];
      if (merged != null) {
        if (missing(merged.teacher) && !missing(s.teacher)) {
          merged.teacher = s.teacher;
        }
        if (merged.credit == 0 && s.credit != null) merged.credit = s.credit!;
      }
    }
    if (changed > 0) sem.invalidateSchedule();
    return changed;
  }

  /// 从 ETA 获取学生个人基础信息（包含主修专业、学院、学号、姓名等）
  static Future<Map<String, dynamic>?> getStudentInfo(
      HttpClient httpClient, Cookie? iPlanetDirectoryPro, {String? studentId}) async {
    try {
      final cookies = await login(httpClient, iPlanetDirectoryPro);

      final endpoints = [
        "https://eta.zju.edu.cn/api/user/info",
        "https://eta.zju.edu.cn/api/student/current",
        "https://eta.zju.edu.cn/api/student/info",
        "https://eta.zju.edu.cn/zftal-xgxt-web/xsxx/xsxxxg/firstLogin.zf",
        "https://eta.zju.edu.cn/zftal-xgxt-web/xsxx/xsxxxg/tableData.zf",
        "https://eta.zju.edu.cn/zftal-xgxt-web/student/xtgl/index/index.zf",
        "https://eta.zju.edu.cn/",
      ];

      for (final endpoint in endpoints) {
        try {
          final uri = Uri.parse(endpoint);
          final request = await httpClient.getUrl(uri).timeout(
              const Duration(seconds: 8),
              onTimeout: () => throw requestTimeout());
          request.headers
            ..add("Referer", "https://eta.zju.edu.cn/")
            ..set('Connection', 'close')
            ..add('User-Agent',
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36')
            ..add('X-Requested-With', 'XMLHttpRequest')
            ..add('Accept', 'application/json, text/html, */*');

          request.cookies.addAll(cookies);
          final response = await request.close().timeout(
              const Duration(seconds: 8),
              onTimeout: () => throw requestTimeout());

          final body = await readResponseBody(response, context: 'ETA 学生信息接口');
          if (response.statusCode == 200 && body.isNotEmpty) {
            try {
              final decoded = jsonDecode(body);
              if (decoded is Map<String, dynamic>) {
                Map<String, dynamic>? dataMap;
                if (decoded.containsKey('data') && decoded['data'] is Map) {
                  dataMap = decoded['data'] as Map<String, dynamic>;
                } else {
                  dataMap = decoded;
                }

                final major = _extractMajorFromMap(dataMap);
                if (major != null && major.isNotEmpty) {
                  return dataMap;
                }
              }
            } catch (_) {}

            // 若返回为 HTML，尝试从页面脚本或文本正则提取
            final majorFromHtml = _extractMajorFromText(body);
            if (majorFromHtml != null && majorFromHtml.isNotEmpty) {
              return {'majorName': majorFromHtml};
            }
          }
        } catch (e) {
          if (kDebugMode) {
            debugPrint('尝试 ETA 接口 $endpoint 失败: $e');
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('ETA 获取学生信息流程失败: $e');
      }
    }
    return null;
  }

  /// 从 ETA 获取主修专业名称
  static Future<String?> getStudentMajor(
      HttpClient httpClient, Cookie? iPlanetDirectoryPro, {String? studentId}) async {
    try {
      final info = await getStudentInfo(httpClient, iPlanetDirectoryPro, studentId: studentId);
      if (info != null) {
        return _extractMajorFromMap(info);
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('ETA 获取主修专业失败: $e');
      }
    }
    return null;
  }

  /// 从 Map 数据中解析专业名称
  static String? _extractMajorFromMap(Map<String, dynamic> map) {
    final candidateKeys = [
      'zymc',
      'ZYMC',
      'majorName',
      'major',
      'zyfxmc',
      'ZYFXMC',
      'evalMajor',
      'bmmc',
      'xymc',
      'XYMC',
      'collegeName',
    ];

    for (final key in candidateKeys) {
      if (map.containsKey(key)) {
        final val = map[key];
        if (val is String &&
            val.trim().isNotEmpty &&
            val.trim() != '未知' &&
            val.trim() != '无') {
          return val.trim();
        }
      }
    }
    return null;
  }

  /// 从 HTML 源码或嵌入 JSON 文本中提取专业全称
  static String? _extractMajorFromText(String text) {
    final patterns = [
      RegExp(r'"(?:majorName|major|zymc|evalMajor)":\s*"([^"]+)"', caseSensitive: false),
      RegExp(r'专业[：:]\s*([^\s<"&]+)'),
      RegExp(r'主修[：:]\s*([^\s<"&]+)'),
      RegExp(r'大类[：:]\s*([^\s<"&]+)'),
    ];

    for (final p in patterns) {
      final m = p.firstMatch(text);
      final val = m?.group(1)?.trim();
      if (val != null &&
          val.isNotEmpty &&
          val != '未知' &&
          val != '无' &&
          !val.contains('&nbsp;')) {
        return val;
      }
    }
    return null;
  }
}
