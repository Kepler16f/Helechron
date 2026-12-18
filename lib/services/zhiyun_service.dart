import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:uuid/uuid.dart';
import 'package:celechron/database/database_helper.dart';
import 'package:celechron/http/zjuServices/zjuam.dart';
import 'package:celechron/http/zjuServices/network_defense.dart';
import 'package:celechron/model/course.dart';
import 'package:celechron/model/period.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/services/diagnostic_log_service.dart';

/// 浙大智云课堂（Zhiyun Classroom）单节录播回放或课程房间详情
class ZhiyunReplayInfo {
  final String? courseId;
  final String? subId;
  final String courseName;
  final String lessonTitle;
  final DateTime? lessonDate;
  final bool hasReplay;
  final bool isLive;
  final bool isLessonSpecific;
  final String livingroomUrl;

  const ZhiyunReplayInfo({
    this.courseId,
    this.subId,
    required this.courseName,
    required this.lessonTitle,
    this.lessonDate,
    this.hasReplay = true,
    this.isLive = false,
    this.isLessonSpecific = false,
    required this.livingroomUrl,
  });
}

/// 课程所处的学年/学期/半学期（秋/冬/春/夏）提示，用于多学期同名课程精准分流
class ZhiyunSemesterHint {
  final int? academicYearStart;
  final int? semesterTerm;
  final String? halfTag;
  final String? exactYearMonth;
  final Set<String> preferredYearMonths;

  const ZhiyunSemesterHint({
    this.academicYearStart,
    this.semesterTerm,
    this.halfTag,
    this.exactYearMonth,
    this.preferredYearMonths = const {},
  });

  String? get scopeKey {
    if (academicYearStart != null && halfTag != null) {
      return '${academicYearStart}_$halfTag';
    }
    if (academicYearStart != null && semesterTerm != null) {
      return '${academicYearStart}_t$semesterTerm';
    }
    if (halfTag != null) return halfTag;
    return exactYearMonth;
  }
}

/// 浙大智云课堂（Zhiyun Classroom）全自动动态同步与回放直达服务
/// 遵循“千人千面、全动态在线发现、绝不死板硬编码”设计原则
class ZhiyunService {
  ZhiyunService._();

  static const String _kZhiyunBaseUrl = 'https://classroom.zju.edu.cn';
  static const String _kZhiyunApiBaseUrl = 'https://yjapi.cmc.zju.edu.cn';
  static const String _kTenantCode = '112';
  static const String _kBrowserUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';

  /// 用户运行时发现与绑定的课程映射表（内存缓存，如 "微积分": "86957"）
  static final Map<String, String> _userCourseIds = {};

  /// 课节回放 sub_id 映射表（"${courseId}_${YYYY-MM-DD}" -> sub_id）
  static final Map<String, String> _knownSubIds = {};

  /// 智云课程目录缓存 (course_id -> 课节列表)
  static final Map<String, List<Map<String, dynamic>>> _catalogueCache = {};
  static final Map<String, DateTime> _catalogueCacheTime = {};

  /// 智云课程元数据缓存 (course_id -> publish/show/term_name/is_off_shelf 等)
  static final Map<String, Map<String, dynamic>> _courseDetailMetaCache = {};

  /// 单节课流媒体存在性短时缓存 ("courseId_subId" -> ({bool isLive, bool hasReplay, DateTime cachedAt}))
  static final Map<String, ({bool isLive, bool hasReplay, DateTime cachedAt})>
  _lessonAvailabilityCache = {};

  /// 实时直播课节元数据缓存 ("courseId_subId" -> 最新课节字典)
  static final Map<String, Map<String, dynamic>> _liveSubItemCache = {};

  static const int _kCacheSchemaVersion = 4;

  /// 智云认证 Token 与用户信息内存缓存
  static String? _cachedZhiyunToken;
  static String? _cachedRawTokenCookie;
  static String? _cachedZhiyunCookieHeader;
  static String? _cachedZhiyunAccount;
  static String? _cachedZhiyunUserId;
  static String? _cachedZhiyunTenantId;
  static String? _cachedSsoCookieValue;
  static DateTime? _cachedSsoCookieTime;
  static int? _serverClockOffsetSec;
  static Future<String?>? _ssoCookieFuture;
  static Future<String?>? _tokenRefreshFuture;
  static bool _tokenRefreshIsForced = false;
  static DateTime? _lastTokenVerifiedAt;
  static Future<int>? _syncFuture;

  /// 创建专用于浙大智云课堂的 HttpClient
  /// 自动直连绕过代理（Clash/VPN），防止内网接口在 SSL 握手时被重置
  static HttpClient createHttpClient({
    Duration timeout = const Duration(seconds: 12),
  }) {
    final client = HttpClient()..connectionTimeout = timeout;
    applyZjuNetworkDefense(client, connectionTimeout: timeout);
    return client;
  }

  static void _logZhiyun(
    String operation,
    String message, {
    CelechronLogLevel level = CelechronLogLevel.info,
    Uri? requestUri,
    int? statusCode,
    String? location,
  }) {
    try {
      DiagnosticLogService.instance.record(
        level: level,
        module: 'zhiyun',
        operation: operation,
        message: message,
        requestUri: requestUri,
        statusCode: statusCode,
        location: location,
      );
    } catch (_) {}
  }

  /// 判断 Yii2 `_token` Cookie 是否为空占位串（如 `...a:2:{i:0;s:6:"_token";i:1;s:0:"";}`）
  @visibleForTesting
  static bool isEmptyYiiTokenCookie(String? rawValue) {
    if (rawValue == null) return true;
    final trimmed = rawValue.trim();
    if (trimmed.isEmpty || trimmed == 'deleted' || trimmed == 'null') {
      return true;
    }
    String decoded;
    try {
      decoded = Uri.decodeComponent(trimmed);
    } catch (_) {
      decoded = trimmed;
    }
    if (decoded.contains('s:0:""')) return true;
    final match = RegExp(
      r'\{i:\d+;s:\d+:"_token";i:\d+;s:(\d+):"([^"]*)";\}',
    ).firstMatch(decoded);
    if (match != null) {
      final len = int.tryParse(match.group(1) ?? '0') ?? 0;
      final inner = match.group(2)?.trim() ?? '';
      return len <= 0 || inner.isEmpty;
    }
    return false;
  }

  /// 清洗并校验智云 Token：自动解包非空 Yii2 `_token` 序列化结构，彻底拒绝 `s:0:""` 空签名壳
  @visibleForTesting
  static String? sanitizeZhiyunToken(String? candidate) {
    if (candidate == null) return null;
    final trimmed = candidate.trim();
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    if (lower == 'null' ||
        lower == 'undefined' ||
        lower == 'deleted' ||
        lower == 'false') {
      return null;
    }
    String decoded;
    try {
      decoded = Uri.decodeComponent(trimmed).trim();
    } catch (_) {
      decoded = trimmed;
    }
    final yiiMatch = RegExp(
      r'\{i:\d+;s:\d+:"_token";i:\d+;s:(\d+):"([^"]*)";\}',
    ).firstMatch(decoded);
    if (yiiMatch != null) {
      final len = int.tryParse(yiiMatch.group(1) ?? '0') ?? 0;
      final inner = yiiMatch.group(2)?.trim() ?? '';
      if (len <= 0 || inner.isEmpty) return null;
      return inner;
    }
    final embeddedJwt = RegExp(
      r'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+',
    ).firstMatch(decoded);
    if (embeddedJwt != null) {
      return embeddedJwt.group(0);
    }
    if (decoded.contains('"_token"') ||
        decoded.contains(':2:{i:') ||
        trimmed.contains('%3A2%3A%7B') ||
        (decoded.startsWith('{') && decoded.endsWith('}'))) {
      return null;
    }
    return decoded.isNotEmpty ? decoded : null;
  }

  /// 从单条智云响应 Cookie 提取有效 Token（空 Yii2 `_token` 返回 null，绝不误取签名外壳或 JSON 用户信息）
  @visibleForTesting
  static String? extractZhiyunTokenFromCookieValue(
    String cookieName,
    String rawValue,
  ) {
    final name = cookieName.trim();
    if (name != '_token' && name != 'token' && name != '_identity') {
      return null;
    }
    if (isEmptyYiiTokenCookie(rawValue)) {
      return null;
    }
    return sanitizeZhiyunToken(rawValue);
  }

  /// 解析当前可用的统一身份认证学号与密码（优先内存 Rx<Scholar>，其次持久化 DatabaseHelper）
  static Future<({String username, String password})?> _resolveZjuCredentials({
    String? username,
    String? password,
  }) async {
    var u = username?.trim();
    var p = password;
    if (u != null && u.isNotEmpty && p != null && p.isNotEmpty) {
      return (username: u, password: p);
    }
    try {
      if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
        final memScholar = Get.find<Rx<Scholar>>(tag: 'scholar').value;
        if ((u == null || u.isEmpty) &&
            (memScholar.username?.trim().isNotEmpty ?? false)) {
          u = memScholar.username!.trim();
        }
        if ((p == null || p.isEmpty) &&
            (memScholar.password?.isNotEmpty ?? false)) {
          p = memScholar.password;
        }
        if (u != null && u.isNotEmpty && p != null && p.isNotEmpty) {
          return (username: u, password: p);
        }
      }
    } catch (_) {}
    try {
      if (Get.isRegistered<DatabaseHelper>(tag: 'db')) {
        final db = Get.find<DatabaseHelper>(tag: 'db');
        final scholar = await db.getScholar();
        u = (u != null && u.isNotEmpty) ? u : scholar.username?.trim();
        p = (p != null && p.isNotEmpty) ? p : scholar.password;
        if (u != null && u.isNotEmpty && p != null && p.isNotEmpty) {
          if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
            final rxScholar = Get.find<Rx<Scholar>>(tag: 'scholar');
            rxScholar.value.username ??= u;
            rxScholar.value.password ??= p;
          }
          return (username: u, password: p);
        }
      }
    } catch (_) {}
    return null;
  }

  /// 获取有效的智云 Token（优先内存，其次 Hive，自动拦截历史残留的空 Yii2 `_token` 外壳）
  static String? getCachedZhiyunToken() {
    _ensureCacheSchemaUpgraded();
    if (_cachedZhiyunToken != null && _cachedZhiyunToken!.isNotEmpty) {
      final cleanMem = sanitizeZhiyunToken(_cachedZhiyunToken);
      if (cleanMem != null) {
        _cachedZhiyunToken = cleanMem;
        return cleanMem;
      }
      _cachedZhiyunToken = null;
    }
    final box = _getHiveBox();
    final saved = box?.get('zhiyun_token')?.toString();
    if (saved != null && saved.isNotEmpty) {
      final cleanSaved = sanitizeZhiyunToken(saved);
      if (cleanSaved != null) {
        _cachedZhiyunToken = cleanSaved;
        if (cleanSaved != saved) {
          box?.put('zhiyun_token', cleanSaved);
        }
        return cleanSaved;
      }
      box?.delete('zhiyun_token');
    }
    return null;
  }

  /// 获取缓存的用户智云学号/账号
  static String? _getCachedAccount() {
    if (_cachedZhiyunAccount != null && _cachedZhiyunAccount!.isNotEmpty) {
      return _cachedZhiyunAccount;
    }
    final box = _getHiveBox();
    final saved = box?.get('zhiyun_account')?.toString();
    if (saved != null && saved.isNotEmpty) {
      _cachedZhiyunAccount = saved;
      return saved;
    }
    return null;
  }

  /// 获取缓存的用户智云平台用户数字 ID
  static String? _getCachedUserId() {
    if (_cachedZhiyunUserId != null && _cachedZhiyunUserId!.isNotEmpty) {
      return _cachedZhiyunUserId;
    }
    final box = _getHiveBox();
    final saved = box?.get('zhiyun_user_id')?.toString();
    if (saved != null && saved.isNotEmpty) {
      _cachedZhiyunUserId = saved;
      return saved;
    }
    return null;
  }

  /// 构建智云前端 getToken() 所需的 PHP 序列化格式 _token Cookie 值
  /// 智云前端正则：`/{i:\d+;s:\d+:"_token";i:\d+;s:\d+:"(.+?)";}/`
  static String buildPhpSerializedTokenCookie(String token) {
    final trimmed = token.trim();
    if (trimmed.isEmpty) return '';
    final cachedRaw = _getCachedRawTokenCookie();
    if (cachedRaw != null &&
        cachedRaw.isNotEmpty &&
        Uri.decodeComponent(cachedRaw).contains(trimmed)) {
      return cachedRaw;
    }
    final raw = 'a:2:{i:0;s:6:"_token";i:1;s:${trimmed.length}:"$trimmed";}';
    return Uri.encodeComponent(raw);
  }

  static String? _getCachedRawTokenCookie() {
    if (_cachedRawTokenCookie != null && _cachedRawTokenCookie!.isNotEmpty) {
      return _cachedRawTokenCookie;
    }
    final box = _getHiveBox();
    final saved = box?.get('zhiyun_raw_token_cookie')?.toString();
    if (saved != null && saved.isNotEmpty) {
      _cachedRawTokenCookie = saved;
      return saved;
    }
    return null;
  }

  /// 获取 CAS 握手阶段保存的智云完整会话 Cookie 串（含 JWTUser、签名 _token、login_cmc_id 等）
  static String? getCachedZhiyunCookieHeader() {
    if (_cachedZhiyunCookieHeader != null &&
        _cachedZhiyunCookieHeader!.isNotEmpty) {
      return _cachedZhiyunCookieHeader;
    }
    final box = _getHiveBox();
    final saved = box?.get('zhiyun_cookie_header')?.toString();
    if (saved != null && saved.isNotEmpty) {
      _cachedZhiyunCookieHeader = saved;
      return saved;
    }
    return null;
  }

  /// 构建发送给 classroom.zju.edu.cn / yjapi.cmc.zju.edu.cn 的完整 Cookie 请求头
  static String buildZhiyunCookieHeader(String? token) {
    final tk = (token ?? getCachedZhiyunToken())?.trim() ?? '';
    final map = <String, String>{};
    final fullHeader = getCachedZhiyunCookieHeader();
    if (fullHeader != null && fullHeader.isNotEmpty) {
      for (final part in fullHeader.split(';')) {
        final seg = part.trim();
        final eq = seg.indexOf('=');
        if (eq > 0) {
          final k = seg.substring(0, eq).trim();
          final v = seg.substring(eq + 1).trim();
          if (k.isNotEmpty && v.isNotEmpty) {
            if (k == '_token' && isEmptyYiiTokenCookie(v)) {
              continue;
            }
            map[k] = v;
          }
        }
      }
    }
    if (tk.isNotEmpty) {
      final rawTkCookie = buildPhpSerializedTokenCookie(tk);
      if (rawTkCookie.isNotEmpty) {
        final existingRaw = map['_token'];
        var matchesCurrent = false;
        if (existingRaw != null && existingRaw.isNotEmpty) {
          try {
            matchesCurrent = Uri.decodeComponent(existingRaw).contains(tk);
          } catch (_) {
            matchesCurrent = existingRaw.contains(tk);
          }
        }
        if (!matchesCurrent) {
          map['_token'] = rawTkCookie;
        }
      }
      map['token'] = tk;
      map.putIfAbsent('tenant_code', () => _kTenantCode);
    }
    return map.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// 获取当前内存缓存的 ZJUAM SSO Cookie（无网络请求）
  static String? getCachedSsoCookieValue() {
    final val = _cachedSsoCookieValue;
    final at = _cachedSsoCookieTime;
    if (val != null &&
        val.isNotEmpty &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 25)) {
      return val;
    }
    return null;
  }

  /// 为智云课堂网页 URL 附加 token 与 tenant_code 参数，确保 WebView 首屏加载即完成鉴权
  static String appendTokenToUrl(String url, String? token) {
    final trimmedUrl = url.trim();
    if (trimmedUrl.isEmpty) return trimmedUrl;
    final tk = (token ?? getCachedZhiyunToken())?.trim() ?? '';
    if (tk.isEmpty || !trimmedUrl.contains('zju.edu.cn')) return trimmedUrl;
    try {
      final uri = Uri.parse(trimmedUrl);
      final qp = Map<String, String>.from(uri.queryParameters);
      qp['token'] = tk;
      qp.putIfAbsent('tenant_code', () => _kTenantCode);
      return uri.replace(queryParameters: qp).toString();
    } catch (_) {
      final sep = trimmedUrl.contains('?') ? '&' : '?';
      return '$trimmedUrl${sep}token=${Uri.encodeQueryComponent(tk)}';
    }
  }

  /// 从智云服务端 HTTP Date 响应头同步时钟偏移（秒），避免本机时钟偏快导致 1P4N 签名触发 403
  static void _syncServerClockFromResponse(HttpClientResponse resp) {
    final rawDate = resp.headers.value(HttpHeaders.dateHeader);
    if (rawDate == null || rawDate.trim().isEmpty) return;
    try {
      final serverEpoch =
          HttpDate.parse(rawDate.trim()).millisecondsSinceEpoch ~/ 1000;
      final localEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      _serverClockOffsetSec = serverEpoch - localEpoch;
    } catch (_) {}
  }

  /// 获取用于智云 1P4N 播放签名的服务端同步时间戳（Unix 秒）
  static int _currentZhiyunSignEpoch() {
    final localEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final offset = _serverClockOffsetSec;
    if (offset != null) {
      return localEpoch + offset;
    }
    // 未观测到服务端 Date 头时回拨 15 秒，防止轻微本机时钟超前被 nginx 拒绝
    return localEpoch - 15;
  }

  /// 判断是否为智云直播 CDN 自带鉴权流（如 livepgc.cmc.zju.edu.cn 或直播 auth_key 流）
  /// 此类直播流已由服务端签发独立 auth_key，无需追加 1P4N 参数或发送门户 Cookie；
  /// 注意：vod.cmc.zju.edu.cn 回放流即使带 auth_key 仍必须附加 1P4N 签名 t，否则返回 403。
  static bool isSelfSignedLiveCdnUrl(String rawUrl, {bool isLive = false}) {
    final lower = rawUrl.trim().toLowerCase();
    if (lower.isEmpty) return false;
    if (lower.contains('livepgc.cmc.zju.edu.cn')) return true;
    if (isLive && lower.contains('auth_key=')) return true;
    return false;
  }

  /// 按照智云课堂前端 1P4N / concatUUID 规范对流媒体地址附加 clientUUID 与播放鉴权签名 t
  static String signPlayUrl(String rawUrl, {bool isLive = false}) {
    var url = rawUrl.trim();
    if (url.isEmpty) return url;
    if (isSelfSignedLiveCdnUrl(url, isLive: isLive)) return url;
    try {
      var uri = Uri.parse(url);
      final qp = Map<String, String>.from(uri.queryParameters);
      if (isLive && qp.containsKey('auth_key')) {
        return url;
      }
      if (!qp.containsKey('clientUUID')) {
        qp['clientUUID'] = const Uuid().v4();
      }
      final hasOpenSign = qp.containsKey('pt') && qp.containsKey('sig');
      if (!hasOpenSign && !qp.containsKey('t')) {
        final userId = _getCachedUserId();
        final tenantId = _cachedZhiyunTenantId ?? _kTenantCode;
        if (userId != null && userId.isNotEmpty) {
          final epoch = _currentZhiyunSignEpoch();
          final path = uri.path;
          final sig = md5
              .convert(utf8.encode('$path$userId$tenantId$epoch'))
              .toString();
          qp['t'] = '$userId-$epoch-$sig';
        }
      }
      return uri.replace(queryParameters: qp).toString();
    } catch (_) {
      return url;
    }
  }

  /// 刷新已签名回放/流媒体地址的 1P4N 时间戳签名 t（保留 auth_key 等原参数）
  static String refreshSignedPlayUrl(String rawUrl, {bool isLive = false}) {
    final url = rawUrl.trim();
    if (url.isEmpty || isSelfSignedLiveCdnUrl(url, isLive: isLive)) return url;
    try {
      final uri = Uri.parse(url);
      final qp = Map<String, String>.from(uri.queryParameters);
      qp.remove('t');
      final stripped = uri.replace(queryParameters: qp).toString();
      return signPlayUrl(stripped, isLive: isLive);
    } catch (_) {
      return url;
    }
  }

  /// 判定智云接口响应是否因未登录/Token 过期/Kong 鉴权拦截（401/403 Auth Forbidden）失败
  static bool _isAuthErrorResponse(int statusCode, String body) {
    if (statusCode == 401 ||
        statusCode == 403 ||
        statusCode == 301 ||
        statusCode == 302) {
      return true;
    }
    final trimmed = body.trimLeft();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('<')) return true;
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('auth forbidden') ||
        lower.startsWith('unauthorized')) {
      return true;
    }
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          final cStr = decoded['code']?.toString() ?? '';
          final mStr = (decoded['msg'] ?? decoded['message'] ?? '')
              .toString()
              .toLowerCase();
          if (cStr == '401' ||
              cStr == '403' ||
              cStr == '-401' ||
              mStr.contains('登录') ||
              mStr.contains('认证') ||
              mStr.contains('unauthorized') ||
              mStr.contains('unauthenticated') ||
              mStr.contains('auth forbidden')) {
            return true;
          }
        }
      } catch (_) {}
    }
    return false;
  }

  /// 为智云课堂 API 请求统一注入鉴权头与 Origin/Referer
  static void _applyZhiyunApiHeaders(
    HttpClientRequest req,
    String? token, {
    Map<String, String>? extraHeaders,
  }) {
    req.headers.set('Accept', 'application/json');
    req.headers.set('Origin', _kZhiyunBaseUrl);
    req.headers.set('Referer', '$_kZhiyunBaseUrl/');
    req.headers.set('User-Agent', _kBrowserUserAgent);
    if (token != null && token.isNotEmpty) {
      req.headers.set('Authorization', 'Bearer $token');
      req.headers.set('Cookie', buildZhiyunCookieHeader(token));
    }
    if (extraHeaders != null) {
      extraHeaders.forEach((k, v) => req.headers.set(k, v));
    }
  }

  /// 通过智云新版 /courseapi/userapi/v1/infosimple 校验 Token 并同步用户 ID 与学号
  static Future<bool> _probeZhiyunUserInfo(
    HttpClient client,
    String token,
  ) async {
    if (token.isEmpty) return false;
    final uris = <Uri>[
      Uri.parse('$_kZhiyunApiBaseUrl/courseapi/userapi/v1/infosimple'),
      Uri.parse('$_kZhiyunBaseUrl/courseapi/userapi/v1/infosimple'),
      Uri.parse('$_kZhiyunBaseUrl/userapi/v1/infosimple'),
    ];
    for (final infoUri in uris) {
      try {
        final req = await client.getUrl(infoUri);
        req.followRedirects = false;
        _applyZhiyunApiHeaders(req, token);
        final resp = await req.close().timeout(const Duration(seconds: 5));
        _syncServerClockFromResponse(resp);
        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join();
          final json = jsonDecode(body);
          if (json is Map) {
            final codeStr = json['code']?.toString() ?? '';
            final rawParams = json['params'] ?? json['data'];
            if ((codeStr == '200' ||
                    codeStr == '0' ||
                    codeStr == '1000' ||
                    json['success'] == true ||
                    rawParams is Map) &&
                rawParams is Map) {
              final uid = (rawParams['id'] ?? rawParams['user_id'])?.toString();
              final acc = (rawParams['account'] ?? rawParams['username'])
                  ?.toString();
              final tid = (rawParams['tenant_id'] ?? rawParams['tenant_code'])
                  ?.toString();
              if ((uid != null && uid.isNotEmpty) ||
                  (acc != null && acc.isNotEmpty)) {
                if (uid != null && uid.isNotEmpty) {
                  _cachedZhiyunUserId = uid;
                }
                if (acc != null && acc.isNotEmpty) {
                  _cachedZhiyunAccount = acc;
                }
                _cachedZhiyunTenantId =
                    (tid != null && tid.isNotEmpty)
                    ? tid
                    : (_cachedZhiyunTenantId ?? _kTenantCode);
                final box = _getHiveBox();
                if (uid != null && uid.isNotEmpty) {
                  box?.put('zhiyun_user_id', uid);
                }
                if (acc != null && acc.isNotEmpty) {
                  box?.put('zhiyun_account', acc);
                }
                _lastTokenVerifiedAt = DateTime.now();
                return true;
              }
            }
          }
        } else {
          await resp.drain();
        }
      } catch (_) {}
    }
    return false;
  }

  /// 确保智云 Token 有效（单飞去重 + 短时验活复用，缺失或过期时自动通过 ZJUAM 重新握手刷新）
  static Future<String?> ensureValidToken({bool forceRefresh = false}) async {
    _ensureCacheSchemaUpgraded();
    if (!forceRefresh) {
      final pending = _tokenRefreshFuture;
      if (pending != null) {
        return await pending;
      }
      final cached = getCachedZhiyunToken();
      final verifiedAt = _lastTokenVerifiedAt;
      if (cached != null &&
          cached.isNotEmpty &&
          verifiedAt != null &&
          DateTime.now().difference(verifiedAt) < const Duration(minutes: 2)) {
        return cached;
      }
    } else {
      _lastTokenVerifiedAt = null;
      final pending = _tokenRefreshFuture;
      if (pending != null && _tokenRefreshIsForced) {
        return await pending;
      }
    }

    final future = _doEnsureValidToken(forceRefresh: forceRefresh);
    _tokenRefreshFuture = future;
    _tokenRefreshIsForced = forceRefresh;
    try {
      return await future;
    } finally {
      if (identical(_tokenRefreshFuture, future)) {
        _tokenRefreshFuture = null;
        _tokenRefreshIsForced = false;
      }
    }
  }

  static Future<String?> _doEnsureValidToken({
    required bool forceRefresh,
  }) async {
    var token = forceRefresh ? null : getCachedZhiyunToken();
    final client = createHttpClient();
    try {
      if (token != null && token.isNotEmpty) {
        final valid = await _probeZhiyunUserInfo(client, token);
        if (valid) {
          return token;
        }
        token = null;
        _lastTokenVerifiedAt = null;
      }

      // Token 无效或过期，使用学号密码重新执行 CAS 认证握手
      final creds = await _resolveZjuCredentials();
      if (creds != null) {
        final ssoCookie = await ZjuAm.getSsoCookie(
          client,
          creds.username,
          creds.password,
        );
        if (ssoCookie != null) {
          final cleanVal = ssoCookie.value.trim();
          if (cleanVal.isNotEmpty) {
            _cachedSsoCookieValue = cleanVal;
            _cachedSsoCookieTime = DateTime.now();
          }
          final refreshed = await _loginZhiyunCas(client, ssoCookie);
          if (refreshed != null && refreshed.isNotEmpty) {
            return refreshed;
          }
        } else {
          _logZhiyun(
            'auth',
            'ZJUAM 统一身份认证未获取到 SSO Cookie',
            level: CelechronLogLevel.warning,
          );
        }
      } else {
        _logZhiyun(
          'auth',
          '跳过智云自动认证：未读取到有效学号或密码凭据',
          level: CelechronLogLevel.warning,
        );
      }
      return token;
    } catch (e) {
      _logZhiyun(
        'auth',
        '刷新智云 Token 异常: $e',
        level: CelechronLogLevel.warning,
      );
      return token;
    } finally {
      client.close(force: true);
    }
  }

  /// 获取当前可用的 ZJUAM 统一身份认证 Cookie 值（iPlanetDirectoryPro），
  /// 用于在内置 WebView 播放智云页面前预注入，避免弹出统一身份认证登录/确认页。
  static Future<String?> ensureSsoCookieValue({
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      final cached = getCachedSsoCookieValue();
      if (cached != null) return cached;
    }
    final pending = _ssoCookieFuture;
    if (pending != null) return await pending;

    final future = _doFetchSsoCookieValue();
    _ssoCookieFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_ssoCookieFuture, future)) {
        _ssoCookieFuture = null;
      }
    }
  }

  static Future<String?> _doFetchSsoCookieValue() async {
    final creds = await _resolveZjuCredentials();
    if (creds == null) {
      return null;
    }
    final client = createHttpClient();
    try {
      final ssoCookie = await ZjuAm.getSsoCookie(
        client,
        creds.username,
        creds.password,
      );
      final val = ssoCookie?.value.trim();
      if (val != null && val.isNotEmpty) {
        _cachedSsoCookieValue = val;
        _cachedSsoCookieTime = DateTime.now();
        return val;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static dynamic _rawStartAt(Map? item) {
    if (item == null) return null;
    return item['start_at'] ??
        item['class_begin'] ??
        item['course_begin'] ??
        item['begin'];
  }

  static dynamic _rawEndAt(Map? item) {
    if (item == null) return null;
    return item['end_at'] ??
        item['class_over'] ??
        item['course_over'] ??
        item['over'];
  }

  static Map<String, dynamic> _normalizeCatalogueItem(
    Map raw, {
    String? knownCourseId,
  }) {
    const lessonTypeSet = <String>{
      'course_live',
      'ilive',
      'olive',
      'large_class',
      'video',
      'courseware',
      'work',
      'exam',
      'discuss',
      'feedback',
      'questionnaire',
      '_coursedetailplay',
    };
    final rawType = raw['type']?.toString().trim().toLowerCase() ?? '';
    final rawIdBeforeMutate = raw['id']?.toString();
    // 必须在把 course_begin 复制到 item['start_at'] 之前基于原始 raw 判断是否为课节记录：
    // get-course-detail 的课节条目均带有 lecturer_name 且不含 course_id，只有纯课程级记录才禁止将 id 兜底为 sub_id。
    final hasLessonSignals =
        raw['sub_title'] != null ||
        raw['sub_status'] != null ||
        raw['class_begin'] != null ||
        raw['start_at'] != null ||
        raw['save_playback'] != null ||
        raw['playback'] != null ||
        raw['sub_content'] != null ||
        lessonTypeSet.contains(rawType) ||
        (knownCourseId != null &&
            knownCourseId.isNotEmpty &&
            rawIdBeforeMutate != null &&
            rawIdBeforeMutate.isNotEmpty &&
            rawIdBeforeMutate != knownCourseId &&
            raw['sub_list'] == null);

    final item = Map<String, dynamic>.from(raw);
    final finalSubSetting = item['final_sub_setting'];
    if (finalSubSetting is Map) {
      for (final key in const [
        'sub_status',
        'live_status',
        'status_label',
        'is_live',
        'live_type',
        'live_url',
        'stream_url',
        'hls_url',
        'start_at',
        'end_at',
        'class_begin',
        'class_over',
        'course_begin',
        'course_over',
      ]) {
        if (item[key] == null && finalSubSetting[key] != null) {
          item[key] = finalSubSetting[key];
        }
      }
    }
    final startRaw = _rawStartAt(item);
    final endRaw = _rawEndAt(item);
    if (item['start_at'] == null && startRaw != null) {
      item['start_at'] = startRaw;
    }
    if (item['end_at'] == null && endRaw != null) {
      item['end_at'] = endRaw;
    }
    final nestedSubId = finalSubSetting is Map
        ? (finalSubSetting['sub_id'] ??
                  finalSubSetting['id'] ??
                  finalSubSetting['course_subject'])
              ?.toString()
        : null;
    final explicitSubId =
        (item['sub_id'] ??
                item['subId'] ??
                item['course_subject'] ??
                item['course_sub_id'] ??
                nestedSubId)
            ?.toString();
    final rawCid = (item['course_id'] ?? knownCourseId)?.toString();
    final rawId = item['id']?.toString();
    final looksLikeCourseLevelRecord =
        !hasLessonSignals &&
        raw['course_id'] == null &&
        (raw['course_title'] != null ||
            raw['realname'] != null ||
            raw['lecturer_name'] != null ||
            raw['term_name'] != null ||
            raw['semester_name'] != null ||
            raw['sub_list'] != null);
    // 仅当条目并非以 id 表示 course_id 的课程级记录时，才允许用 id 兜底 sub_id
    final fallbackId =
        (rawId != null &&
            rawId.isNotEmpty &&
            finalSubSetting == null &&
            !looksLikeCourseLevelRecord &&
            (rawCid == null || rawCid.isEmpty || rawId != rawCid))
        ? rawId
        : null;
    var subId = (explicitSubId != null && explicitSubId.isNotEmpty)
        ? explicitSubId
        : fallbackId;
    if (rawCid != null && rawCid.isNotEmpty && subId == rawCid) {
      subId = null;
    }
    if (subId != null && subId.isNotEmpty) {
      item['sub_id'] = subId;
    } else {
      item.remove('sub_id');
    }
    final title =
        item['title']?.toString() ??
        item['sub_title']?.toString() ??
        item['course_title']?.toString();
    if (title != null && title.isNotEmpty) {
      item['title'] ??= title;
    }
    return item;
  }

  static final _semesterTagRegex = RegExp(
    r'[\(\[（【]\s*(\d{4}[-~]\d{4})?\s*(秋冬|春夏|秋学期|冬学期|春学期|夏学期|前半学期|后半学期|秋|冬|春|夏|前半|后半)\s*[\)\]）】]',
    caseSensitive: false,
  );
  static final _academicYearTagRegex = RegExp(
    r'[\(\[（【]?\b\d{4}[-~]\d{4}(秋冬|春夏|秋|冬|春|夏)?\b[\)\]）】]?',
    caseSensitive: false,
  );

  /// 提取纯净课程名称（去除末尾教学班编号、学期修饰、括号编号等，提高智云课堂检索命中率）
  static String cleanCourseName(String courseName) {
    var cleaned = courseName.trim();
    // 替换中文全角括号为半角便于统一处理
    cleaned = cleaned.replaceAll('（', '(').replaceAll('）', ')');
    cleaned = cleaned.replaceAll('【', '[').replaceAll('】', ']');
    // 去除秋冬/春夏学期及学年标签（解决冬学期换学期导致的匹配失败）
    cleaned = cleaned.replaceAll(_semesterTagRegex, '');
    cleaned = cleaned.replaceAll(_academicYearTagRegex, '');
    // 去除末尾诸如 (01), (02), (01班), [01], [01班] 的班级编号（保留单数字如 (3) 的课程序号）
    cleaned = cleaned.replaceAll(
      RegExp(r'[\(\[]\s*(0\d+|\d{2,}|\d+班)\s*[\)\]]$'),
      '',
    );
    cleaned = cleaned.replaceAll(RegExp(r'-\d+$'), '');
    return cleaned.trim();
  }

  /// 提取核心课程名称（去除荣誉 (H) 标记、班级号、学期标记以及 (网络)/(线上)/(双语)/(全英文)/(MOOC)/(慕课) 等模式标签）
  static String extractCoreCourseName(String name) {
    var s = stripHonorsTag(name).trim();
    s = s.replaceAll('（', '(').replaceAll('）', ')');
    s = s.replaceAll('【', '[').replaceAll('】', ']');
    // 移除学期与学年修饰
    s = s.replaceAll(_semesterTagRegex, '');
    s = s.replaceAll(_academicYearTagRegex, '');
    // 移除常见教学修饰标签
    s = s.replaceAll(
      RegExp(
        r'[\(\[]\s*(网络|线上|线下|双语|全英文|英文|mooc|MOOC|慕课|研讨|实验|翻转|翻转课堂|理论|通识|通识核心|选修|必修)\s*[\)\]]',
        caseSensitive: false,
      ),
      '',
    );
    // 移除班级号如 (01), (01班)（保留 (3) 单数字序号）
    s = s.replaceAll(RegExp(r'[\(\[]\s*(0\d+|\d{2,}|\d+班)\s*[\)\]]'), '');
    s = s.replaceAll(RegExp(r'-\d+$'), '');
    return s.trim();
  }

  /// 判断课程是否为荣誉课程（带 (H)、（H）、[H]、荣誉等标记）
  static bool isHonorsCourse(String name) {
    final lower = name.toLowerCase();
    return lower.contains('(h)') ||
        lower.contains('（h）') ||
        lower.contains('[h]') ||
        lower.contains('【h】') ||
        lower.contains('(荣誉)') ||
        lower.contains('（荣誉）') ||
        lower.contains('荣誉课程') ||
        RegExp(
          r'[\(（\[【]\s*h\s*[\)）\]】]',
          caseSensitive: false,
        ).hasMatch(name) ||
        RegExp(r'\bh\b', caseSensitive: false).hasMatch(name) ||
        RegExp(
          r'[\u4e00-\u9fa5]h$',
          caseSensitive: false,
        ).hasMatch(name.trim());
  }

  /// 移除课程名称中的荣誉课程 (H) 标记（用于在两者均为荣誉课程时进一步比对核心名称）
  static String stripHonorsTag(String name) {
    return name
        .replaceAll(
          RegExp(r'[\(（\[【]\s*h\s*[\)）\]】]', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'[\(（\[【]\s*荣誉\s*[\)）\]】]'), '')
        .replaceAll('荣誉课程', '')
        .replaceAll('荣誉', '')
        .replaceAll(RegExp(r'\bh\b', caseSensitive: false), '')
        .trim();
  }

  /// 提取课程等级（甲、乙、丙、丁），若无则返回 null
  static String? extractCourseTier(String name) {
    final m = RegExp(r'[\(（]([甲乙丙丁])[\)）]').firstMatch(name);
    if (m != null) return m.group(1);
    final m2 = RegExp(r'([甲乙丙丁])(?=[ⅠⅡⅢⅣ1-4一二三四\s\(\)（）]|$)').firstMatch(name);
    return m2?.group(1);
  }

  /// 提取课程序号（1, 2, 3, 4 或 Ⅰ, Ⅱ, Ⅲ, Ⅳ 及末尾 ASCII 罗马数字 I/II/III/IV），若无则返回 null
  static String? extractCourseSequence(String name) {
    if (name.contains(RegExp(r'[Ⅰⅰ]'))) return '1';
    if (name.contains(RegExp(r'[Ⅱⅱ]'))) return '2';
    if (name.contains(RegExp(r'[Ⅲⅲ]'))) return '3';
    if (name.contains(RegExp(r'[Ⅳⅳ]'))) return '4';
    final asciiRoman = RegExp(
      r'[\u4e00-\u9fa5\(（\[【\)）\]】\s](IV|III|II|I)[\)）\]】\s]*$',
      caseSensitive: false,
    ).firstMatch(name.trim());
    if (asciiRoman != null) {
      switch (asciiRoman.group(1)!.toUpperCase()) {
        case 'I':
          return '1';
        case 'II':
          return '2';
        case 'III':
          return '3';
        case 'IV':
          return '4';
      }
    }
    final m = RegExp(r'[\(（\s]([1-4一二三四])[\)）\s]?$').firstMatch(name);
    if (m != null) {
      final s = m.group(1)!;
      if (s == '1' || s == '一') return '1';
      if (s == '2' || s == '二') return '2';
      if (s == '3' || s == '三') return '3';
      if (s == '4' || s == '四') return '4';
    }
    return null;
  }

  /// 根据浙大标准作息节次（第 1..13 节）推导首节上课时间（时, 分）
  static ({int hour, int minute})? _extractZjuSectionStartClock(String text) {
    final secMatch = RegExp(r'第\s*(\d{1,2})').firstMatch(text);
    if (secMatch == null) return null;
    final sec = int.tryParse(secMatch.group(1)!);
    switch (sec) {
      case 1:
        return (hour: 8, minute: 0);
      case 2:
        return (hour: 8, minute: 50);
      case 3:
        return (hour: 10, minute: 0);
      case 4:
        return (hour: 10, minute: 50);
      case 5:
        return (hour: 11, minute: 40);
      case 6:
        return (hour: 13, minute: 25);
      case 7:
        return (hour: 14, minute: 15);
      case 8:
        return (hour: 15, minute: 5);
      case 9:
        return (hour: 16, minute: 15);
      case 10:
        return (hour: 17, minute: 5);
      case 11:
        return (hour: 18, minute: 50);
      case 12:
        return (hour: 19, minute: 40);
      case 13:
        return (hour: 20, minute: 30);
      default:
        return null;
    }
  }

  static String _combinedCatalogueItemTitles(Map? item) {
    if (item == null) return '';
    final subTitle = item['sub_title']?.toString().trim() ?? '';
    final title = item['title']?.toString().trim() ?? '';
    if (subTitle.isNotEmpty && title.isNotEmpty && subTitle != title) {
      return '$subTitle $title';
    }
    return subTitle.isNotEmpty ? subTitle : title;
  }

  /// 从课节条目提取日期时间：优先时间戳，其次 date 字段，最后从形如 "2026-12-15第1-2节" 的标题解析日期与节次时刻
  static DateTime? _extractLessonDateFromItem(Map? item) {
    if (item == null) return null;
    final ts = parseZhiyunTimestamp(_rawStartAt(item));
    if (ts != null) return ts;
    final dateField = parseZhiyunTimestamp(item['date']);
    final combinedTitle = _combinedCatalogueItemTitles(item);
    if (dateField != null) {
      if (dateField.hour == 0 && dateField.minute == 0) {
        final clock = _extractZjuSectionStartClock(combinedTitle);
        if (clock != null) {
          return DateTime(
            dateField.year,
            dateField.month,
            dateField.day,
            clock.hour,
            clock.minute,
          );
        }
      }
      return dateField;
    }
    final ymdMatch = RegExp(
      r'(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})',
    ).firstMatch(combinedTitle);
    if (ymdMatch != null) {
      final y = int.tryParse(ymdMatch.group(1)!);
      final m = int.tryParse(ymdMatch.group(2)!);
      final d = int.tryParse(ymdMatch.group(3)!);
      if (y != null &&
          m != null &&
          d != null &&
          m >= 1 &&
          m <= 12 &&
          d >= 1 &&
          d <= 31) {
        final clock = _extractZjuSectionStartClock(combinedTitle);
        final hmMatch = clock == null
            ? RegExp(r'(\d{1,2}):(\d{2})').firstMatch(combinedTitle)
            : null;
        final hour =
            clock?.hour ??
            (hmMatch != null ? int.parse(hmMatch.group(1)!) : 0);
        final minute =
            clock?.minute ??
            (hmMatch != null ? int.parse(hmMatch.group(2)!) : 0);
        return DateTime(y, m, d, hour, minute);
      }
    }
    return null;
  }

  /// 安全解析智云可能为秒级、毫秒级或日期字符串的时间戳
  static DateTime? parseZhiyunTimestamp(dynamic value) {
    if (value == null) return null;
    if (value is DateTime) return value;
    final rawStr = value.toString().trim();
    if (rawStr.isEmpty) return null;
    final numVal = int.tryParse(rawStr);
    if (numVal != null) {
      if (numVal > 8640000000000000) return null;
      if (numVal <= 0) return null;
      if (numVal > 100000000000) {
        return DateTime.fromMillisecondsSinceEpoch(numVal);
      } else {
        return DateTime.fromMillisecondsSinceEpoch(numVal * 1000);
      }
    }
    final doubleVal = double.tryParse(rawStr);
    if (doubleVal != null) {
      if (!doubleVal.isFinite || doubleVal > 8640000000000000) return null;
      final asInt = doubleVal.toInt();
      if (asInt <= 0) return null;
      return asInt > 100000000000
          ? DateTime.fromMillisecondsSinceEpoch(asInt)
          : DateTime.fromMillisecondsSinceEpoch(asInt * 1000);
    }
    return DateTime.tryParse(rawStr) ??
        DateTime.tryParse(rawStr.replaceAll('/', '-'));
  }

  /// 对课程名进行多维度归一化处理（用于智能模糊匹配教务网课程与智云“我的课程”）
  static String normalizeCourseName(String name) {
    var s = stripHonorsTag(name).trim().toLowerCase();
    // 替换中文全角括号为半角
    s = s.replaceAll('（', '(').replaceAll('）', ')');
    s = s.replaceAll('【', '[').replaceAll('】', ']');
    // 移除学期标签与学年标签
    s = s.replaceAll(_semesterTagRegex, '');
    s = s.replaceAll(_academicYearTagRegex, '');
    // 去除末尾诸如 (01), (02), (1班) 的教学班编号（绝不去除 (3) 单数字序号）
    s = s.replaceAll(RegExp(r'\((0\d+|\d{2,}|\d+班)\)$'), '');
    // 统一末尾或括号包裹的 ASCII 罗马数字 I/II/III/IV 为阿拉伯数字（如 微积分(甲)I -> 微积分(甲)1）
    s = s.replaceAllMapped(
      RegExp(r'([\u4e00-\u9fa5\(\[\)\]\s])(iv|iii|ii|i)([\)\]\s]*)$'),
      (m) {
        final roman = m.group(2)!;
        final mapped = roman == 'iv'
            ? '4'
            : roman == 'iii'
            ? '3'
            : roman == 'ii'
            ? '2'
            : '1';
        return '${m.group(1)}$mapped${m.group(3)}';
      },
    );
    // 统一罗马数字为阿拉伯数字
    s = s
        .replaceAll('ⅰ', '1')
        .replaceAll('Ⅰ', '1')
        .replaceAll('ⅱ', '2')
        .replaceAll('Ⅱ', '2')
        .replaceAll('ⅲ', '3')
        .replaceAll('Ⅲ', '3')
        .replaceAll('ⅳ', '4')
        .replaceAll('Ⅳ', '4');
    // 统一中文数字
    s = s
        .replaceAll('一', '1')
        .replaceAll('二', '2')
        .replaceAll('三', '3')
        .replaceAll('四', '4');
    // 去除所有空白
    s = s.replaceAll(RegExp(r'\s+'), '');
    // 去除括号
    s = s.replaceAll('(', '').replaceAll(')', '');
    return s;
  }

  /// 智能判断教务网课程名称与智云课堂课程名称是否匹配
  static bool matchesCourseName(String scheduleName, String zhiyunName) {
    // 1. 荣誉课程 (H) 严格互斥：一带 (H) 另一不带 (H) 坚决不匹配，绝不混淆
    if (isHonorsCourse(scheduleName) != isHonorsCourse(zhiyunName)) {
      return false;
    }

    // 2. 课程等级（甲/乙/丙/丁）严格互斥：等级不同坚决不匹配
    final tier1 = extractCourseTier(scheduleName);
    final tier2 = extractCourseTier(zhiyunName);
    if (tier1 != null && tier2 != null && tier1 != tier2) {
      return false;
    }

    // 3. 课程序号（Ⅰ/Ⅱ/Ⅲ/Ⅳ 或 1/2/3/4）严格互斥：序号不同坚决不匹配
    final seq1 = extractCourseSequence(scheduleName);
    final seq2 = extractCourseSequence(zhiyunName);
    if (seq1 != null && seq2 != null && seq1 != seq2) {
      return false;
    }

    final s1 = normalizeCourseName(scheduleName);
    final s2 = normalizeCourseName(zhiyunName);

    // 4. 归一化完全一致
    if (s1 == s2) return true;

    // 4.1 核心课程名称一致（去除 (网络)、(慕课)、(全英文)、班级号等修饰后）
    final core1 = normalizeCourseName(extractCoreCourseName(scheduleName));
    final core2 = normalizeCourseName(extractCoreCourseName(zhiyunName));
    if (core1.isNotEmpty && core1 == core2) return true;

    // 5. Python 课程识别（如 面向对象程序设计(Python)、程序设计基础(Python)、Python程序设计）
    if (s1.contains('python') && s2.contains('python')) {
      return true;
    }

    // 6. 大学英语 / 英语课程（分级匹配 1/2/3/4 或通用大学英语/学术英语等）
    if ((s1.contains('英语') || s1.contains('english')) &&
        (s2.contains('英语') || s2.contains('english'))) {
      for (final level in ['1', '2', '3', '4']) {
        if (s1.contains(level) && s2.contains(level)) {
          return true;
        }
      }
      if (!s1.contains(RegExp(r'[1-4]')) && !s2.contains(RegExp(r'[1-4]'))) {
        return true;
      }
      return false;
    }

    // 7. 线性代数、微积分与各专业课包含关系（要求长度 >= 3，如“电工学”、“运筹学”等，且等级序号已排除冲突）
    if (s1.length >= 3 && s2.contains(s1)) return true;
    if (s2.length >= 3 && s1.contains(s2)) return true;
    if (core1.length >= 3 && s2.contains(core1)) return true;
    if (core2.length >= 3 && s1.contains(core2)) return true;

    return false;
  }

  /// 获取本地持久化缓存的“我的课程”列表
  static List<Map<String, dynamic>> getMySyncedCourses() {
    try {
      final box = _getHiveBox();
      final raw = box?.get('zhiyun_my_courses');
      if (raw != null && raw is String && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          return decoded
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
      }
    } catch (e) {
      debugPrint('[ZhiyunService] 读取已同步课程列表失败: $e');
    }
    return const [];
  }

  /// 获取本地持久化缓存的“我的课程”具体排课节次列表（包含上课时间、直播与回放映射）
  static List<Map<String, dynamic>> getMySyncedSessions() {
    try {
      final box = _getHiveBox();
      final raw = box?.get('zhiyun_my_sessions');
      if (raw != null && raw is String && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          return decoded
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
      }
    } catch (e) {
      debugPrint('[ZhiyunService] 读取已同步排课节次失败: $e');
    }
    return const [];
  }

  /// 判断该课程是否属于非录播课程（例如身体素质课、体育课、体测等显然不可能有智云回放的课程）
  static bool isRecordableCourse(String courseName, {String? courseCode}) {
    // 不在渲染阶段读取或写入自动匹配的课程 ID。
    if (_manualCourseId(courseName, courseCode: courseCode) != null) {
      return true;
    }

    final name = cleanCourseName(courseName);

    // 明确属于录播/理论类课程，绝不误拦截（军事理论必定属于课堂理论讲授录播）
    if (name.contains('军事理论') ||
        name.contains('理论') ||
        name.contains('概论') ||
        name.contains('研讨') ||
        name.contains('素养') ||
        name.contains('思修') ||
        name.contains('马原') ||
        name.contains('毛概') ||
        name.contains('史纲')) {
      return true;
    }

    const nonRecordableKeywords = [
      '体育',
      '身体素质',
      '体质健康',
      '体测',
      '体能',
      '专项',
      '太极',
      '游泳',
      '篮球',
      '足球',
      '排球',
      '乒乓球',
      '羽毛球',
      '网球',
      '健美操',
      '武术',
      '轮滑',
      '定向越野',
      '散打',
      '跆拳道',
      '击剑',
      '龙舟',
      '皮划艇',
      '瑜伽',
      '形策',
      '形式与政策',
      '形势与政策',
      '军训',
      '军事技能',
      '生产实习',
      '认知实习',
      '金工实习',
      '毕业设计',
      '毕业论文',
      '创新实践',
      '社会实践',
      '劳动实践',
    ];

    for (final kw in nonRecordableKeywords) {
      if (name.contains(kw)) {
        return false;
      }
    }
    return true;
  }

  /// 获取 Hive optionsBox 引用
  static Box? _getHiveBox() {
    try {
      if (Get.isRegistered<DatabaseHelper>(tag: 'db')) {
        final db = Get.find<DatabaseHelper>(tag: 'db');
        return db.optionsBox;
      }
    } catch (_) {}
    try {
      if (Hive.isBoxOpen('dbOptions')) {
        return Hive.box('dbOptions');
      }
    } catch (_) {}
    return null;
  }

  /// 判断用户是否对该课程执行过显式解绑
  static bool isExplicitlyUnbound(String courseName, {String? courseCode}) {
    final box = _getHiveBox();
    if (box == null) return false;
    final cleaned = cleanCourseName(courseName);
    final normalized = normalizeCourseName(courseName);
    final core = extractCoreCourseName(courseName);
    final coreNormalized = normalizeCourseName(core);
    return box.get('zhiyun_unbind_$cleaned') == true ||
        box.get('zhiyun_unbind_$courseName') == true ||
        box.get('zhiyun_unbind_$normalized') == true ||
        (core.isNotEmpty && box.get('zhiyun_unbind_$core') == true) ||
        (coreNormalized.isNotEmpty &&
            box.get('zhiyun_unbind_$coreNormalized') == true) ||
        (courseCode != null &&
            courseCode.isNotEmpty &&
            box.get('zhiyun_unbind_$courseCode') == true);
  }

  static String _normalizeYearMonth(String raw) {
    final trimmed = raw.trim();
    final m = RegExp(r'^(\d{4})-(\d{1,2})$').firstMatch(trimmed);
    if (m != null) {
      return '${m.group(1)}-${m.group(2)!.padLeft(2, '0')}';
    }
    return trimmed;
  }

  static String? _normalizeHalfTag(String? raw, {int? defaultTerm}) {
    if (raw == null) return null;
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return null;
    if (trimmed == 'autumn' || trimmed == 'fall') return 'autumn';
    if (trimmed == 'winter') return 'winter';
    if (trimmed == 'spring') return 'spring';
    if (trimmed == 'summer') return 'summer';
    return _extractHalfTagFromText(raw, defaultTerm: defaultTerm);
  }

  static String? _extractHalfTagFromText(String text, {int? defaultTerm}) {
    if (text.isEmpty) return null;
    final sanitized = text
        .replaceAll('秋冬', ' ')
        .replaceAll('春夏', ' ')
        .replaceAll('冬春', ' ')
        .replaceAll('夏秋', ' ')
        .replaceAll('春秋', ' ');
    if (RegExp(r'(秋学期|[（(\[【\s]秋[）)\]】\s]?|秋$)').hasMatch(sanitized)) {
      return 'autumn';
    }
    if (RegExp(r'(冬学期|[（(\[【\s]冬[）)\]】\s]?|冬$)').hasMatch(sanitized)) {
      return 'winter';
    }
    if (RegExp(r'(春学期|[（(\[【\s]春[）)\]】\s]?|春$)').hasMatch(sanitized)) {
      return 'spring';
    }
    if (RegExp(r'(夏学期|[（(\[【\s]夏[）)\]】\s]?|夏$)').hasMatch(sanitized)) {
      return 'summer';
    }
    if (RegExp(r'(前半学期|[（(\[【]前半[）)\]】]|^前半$)').hasMatch(sanitized)) {
      return defaultTerm == 2 ? 'spring' : 'autumn';
    }
    if (RegExp(r'(后半学期|[（(\[【]后半[）)\]】]|^后半$)').hasMatch(sanitized)) {
      return defaultTerm == 2 ? 'summer' : 'winter';
    }
    return null;
  }

  static ({int? yearStart, int? term}) _parseYearAndTerm(String text) {
    if (text.isEmpty) return (yearStart: null, term: null);
    final codeMatch = RegExp(r'(\d{4})-(\d{4})-([12])').firstMatch(text);
    if (codeMatch != null) {
      return (
        yearStart: int.tryParse(codeMatch.group(1)!),
        term: int.tryParse(codeMatch.group(3)!),
      );
    }
    final nameMatch = RegExp(
      r'(\d{4})[-~](\d{4})\s*(?:学年)?\s*(秋冬|春夏|秋|冬|春|夏)?',
    ).firstMatch(text);
    if (nameMatch != null) {
      final tag = nameMatch.group(3) ?? '';
      int? term;
      if (tag.contains('秋') || tag.contains('冬')) {
        term = 1;
      } else if (tag.contains('春') || tag.contains('夏')) {
        term = 2;
      }
      return (yearStart: int.tryParse(nameMatch.group(1)!), term: term);
    }
    return (yearStart: null, term: null);
  }

  static String? _inferHalfFromMonths(
    Iterable<String> months, {
    int? defaultTerm,
    String termText = '',
  }) {
    final monthNums = <int>[];
    for (final ym in months) {
      final norm = _normalizeYearMonth(ym);
      final m = int.tryParse(norm.split('-').last);
      if (m != null) monthNums.add(m);
    }
    if (monthNums.isEmpty) return null;

    final hasSpringOrSummerHint =
        termText.contains('春') || termText.contains('夏') || defaultTerm == 2;
    final hasAutumnOrWinterHint =
        termText.contains('秋') || termText.contains('冬') || defaultTerm == 1;

    if (monthNums.every((m) => m == 8 || m == 9 || m == 10)) {
      if (monthNums.every((m) => m == 8) && hasSpringOrSummerHint) {
        return 'summer';
      }
      return 'autumn';
    }
    if (monthNums.every((m) => m == 11 || m == 12 || m == 1 || m == 2)) {
      if (monthNums.every((m) => m == 2) && hasSpringOrSummerHint) {
        return 'spring';
      }
      return 'winter';
    }
    if (monthNums.every((m) => m == 2 || m == 3 || m == 4)) {
      if (monthNums.every((m) => m == 2) && hasAutumnOrWinterHint) {
        return 'winter';
      }
      return 'spring';
    }
    if (monthNums.every((m) => m == 5 || m == 6 || m == 7)) {
      return 'summer';
    }
    return null;
  }

  /// 根据课程对象、选课代码、所在学期与目标上课日期推断所属学年/学期/半学期（秋/冬/春/夏）
  static ZhiyunSemesterHint inferSemesterHint({
    Course? course,
    String? courseCode,
    String? courseName,
    String? semesterName,
    String? preferredHalfTag,
    DateTime? targetDate,
  }) {
    int? yearStart;
    int? term;
    final codeSources = <String>[
      if (courseCode != null && courseCode.isNotEmpty) courseCode,
      if (course?.id != null && course!.id!.isNotEmpty) course.id!,
      if (course != null)
        for (final s in course.sessions)
          if (s.id != null && s.id!.isNotEmpty) s.id!,
      if (semesterName != null && semesterName.isNotEmpty) semesterName,
    ];
    for (final src in codeSources) {
      final parsed = _parseYearAndTerm(src);
      yearStart ??= parsed.yearStart;
      term ??= parsed.term;
      if (yearStart != null && term != null) break;
    }

    final rawName = courseName ?? course?.name ?? '';
    if ((yearStart == null || term == null) && rawName.isNotEmpty) {
      final parsed = _parseYearAndTerm(rawName);
      yearStart ??= parsed.yearStart;
      term ??= parsed.term;
    }

    String? halfTag;
    if (course != null && course.sessions.isNotEmpty) {
      final hasFirst = course.sessions.any((s) => s.firstHalf);
      final hasSecond = course.sessions.any((s) => s.secondHalf);
      if (hasFirst && !hasSecond) {
        halfTag = (term == 2) ? 'spring' : 'autumn';
      } else if (hasSecond && !hasFirst) {
        halfTag = (term == 2) ? 'summer' : 'winter';
      }
    }

    String? exactYearMonth;
    if (targetDate != null) {
      final y = targetDate.year;
      final m = targetDate.month;
      exactYearMonth = '$y-${m.toString().padLeft(2, '0')}';
      if (m == 8) {
        if (term == 2) {
          halfTag ??= 'summer';
          yearStart ??= y - 1;
        } else {
          halfTag ??= 'autumn';
          yearStart ??= y;
          term ??= 1;
        }
      } else if (m == 9 || m == 10) {
        halfTag ??= 'autumn';
        yearStart ??= y;
        term ??= 1;
      } else if (m == 11 || m == 12) {
        halfTag ??= 'winter';
        yearStart ??= y;
        term ??= 1;
      } else if (m == 1) {
        halfTag ??= 'winter';
        yearStart ??= y - 1;
        term ??= 1;
      } else if (m == 2) {
        yearStart ??= y - 1;
        if (term == 2 || (term == null && targetDate.day >= 20)) {
          halfTag ??= 'spring';
          term ??= 2;
        } else {
          halfTag ??= 'winter';
          term ??= 1;
        }
      } else if (m == 3 || m == 4) {
        halfTag ??= 'spring';
        yearStart ??= y - 1;
        term ??= 2;
      } else {
        halfTag ??= 'summer';
        yearStart ??= y - 1;
        term ??= 2;
      }
    } else {
      final normalizedPref = _normalizeHalfTag(
        preferredHalfTag,
        defaultTerm: term,
      );
      if (normalizedPref != null && normalizedPref.isNotEmpty) {
        halfTag ??= normalizedPref;
      }
      halfTag ??= _extractHalfTagFromText(rawName, defaultTerm: term);
      if (halfTag == 'autumn' || halfTag == 'winter') {
        term ??= 1;
      } else if (halfTag == 'spring' || halfTag == 'summer') {
        term ??= 2;
      }
    }

    final preferred = <String>{};
    if (yearStart != null) {
      if (halfTag == 'autumn') {
        preferred.addAll(['$yearStart-08', '$yearStart-09', '$yearStart-10']);
      } else if (halfTag == 'winter') {
        preferred.addAll([
          '$yearStart-11',
          '$yearStart-12',
          '${yearStart + 1}-01',
          '${yearStart + 1}-02',
        ]);
      } else if (halfTag == 'spring') {
        preferred.addAll([
          '${yearStart + 1}-02',
          '${yearStart + 1}-03',
          '${yearStart + 1}-04',
        ]);
      } else if (halfTag == 'summer') {
        preferred.addAll([
          '${yearStart + 1}-05',
          '${yearStart + 1}-06',
          '${yearStart + 1}-07',
        ]);
      } else if (term == 1) {
        preferred.addAll([
          '$yearStart-08',
          '$yearStart-09',
          '$yearStart-10',
          '$yearStart-11',
          '$yearStart-12',
          '${yearStart + 1}-01',
          '${yearStart + 1}-02',
        ]);
      } else if (term == 2) {
        preferred.addAll([
          '${yearStart + 1}-02',
          '${yearStart + 1}-03',
          '${yearStart + 1}-04',
          '${yearStart + 1}-05',
          '${yearStart + 1}-06',
          '${yearStart + 1}-07',
        ]);
      }
    }
    if (exactYearMonth != null) {
      preferred.add(exactYearMonth);
    }

    return ZhiyunSemesterHint(
      academicYearStart: yearStart,
      semesterTerm: term,
      halfTag: halfTag,
      exactYearMonth: exactYearMonth,
      preferredYearMonths: preferred,
    );
  }

  static bool isCourseOffShelfMeta(Map? data) {
    if (data == null) return false;
    if (data['is_off_shelf'] == true) return true;
    final publish = data['publish']?.toString().trim();
    final show = data['show']?.toString().trim().toLowerCase();
    return publish == '2' || show == 'no';
  }

  static int scoreSemesterMatch(
    ZhiyunSemesterHint hint, {
    String title = '',
    String? termName,
    Iterable<dynamic>? activeMonths,
    List<DateTime>? lessonDates,
    Map? meta,
    DateTime? nowForTiebreak,
  }) {
    if (isCourseOffShelfMeta(meta)) return -1000;

    int score = 0;
    final combined = '${termName ?? ''} $title'.trim();

    final ymMatch = RegExp(r'(\d{4})[-~](\d{4})').firstMatch(combined);
    if (ymMatch != null && hint.academicYearStart != null) {
      final candStart = int.tryParse(ymMatch.group(1)!);
      if (candStart == hint.academicYearStart) {
        score += 100;
      } else if (candStart != null) {
        score -= 150;
      }
    }

    final candHalf = _extractHalfTagFromText(
      combined,
      defaultTerm: hint.semesterTerm,
    );
    final isFullAutumnWinter = combined.contains('秋冬');
    final isFullSpringSummer = combined.contains('春夏');
    final hasExactLessonInCatalogue =
        hint.exactYearMonth != null &&
        lessonDates != null &&
        lessonDates.any(
          (dt) =>
              '${dt.year}-${dt.month.toString().padLeft(2, '0')}' ==
              hint.exactYearMonth,
        );
    final isSameFullTermHalfPair =
        ((hint.halfTag == 'autumn' || hint.halfTag == 'winter') &&
            (candHalf == 'autumn' || candHalf == 'winter')) ||
        ((hint.halfTag == 'spring' || hint.halfTag == 'summer') &&
            (candHalf == 'spring' || candHalf == 'summer'));
    if (hint.halfTag != null) {
      if (candHalf == hint.halfTag) {
        score += 60;
      } else if (candHalf != null) {
        // 若目录中已真实包含目标当月课节，说明智云将整门秋冬/春夏课归档在前半学期标签下，不作重罚
        score -= (hasExactLessonInCatalogue && isSameFullTermHalfPair)
            ? 20
            : 120;
      } else if ((hint.halfTag == 'autumn' || hint.halfTag == 'winter') &&
          isFullAutumnWinter) {
        score += 20;
      } else if ((hint.halfTag == 'spring' || hint.halfTag == 'summer') &&
          isFullSpringSummer) {
        score += 20;
      }
    }

    final normMonths = <String>{};
    if (activeMonths != null) {
      for (final m in activeMonths) {
        final s = _normalizeYearMonth(m.toString());
        if (s.isNotEmpty) normMonths.add(s);
      }
    }
    if (normMonths.isNotEmpty) {
      if (hint.exactYearMonth != null &&
          normMonths.contains(hint.exactYearMonth)) {
        score += 90;
      } else if (hint.preferredYearMonths.isNotEmpty) {
        final overlap = normMonths
            .intersection(hint.preferredYearMonths)
            .length;
        if (overlap > 0) {
          score += 50;
        } else {
          score -= 80;
        }
      }
    }

    if (lessonDates != null && lessonDates.isNotEmpty) {
      int exactCount = 0;
      int prefCount = 0;
      int yearCount = 0;
      for (final dt in lessonDates) {
        final ym = '${dt.year}-${dt.month.toString().padLeft(2, '0')}';
        if (hint.exactYearMonth != null && ym == hint.exactYearMonth) {
          exactCount++;
        }
        if (hint.preferredYearMonths.contains(ym)) {
          prefCount++;
        }
        if (hint.academicYearStart != null) {
          final start = DateTime(hint.academicYearStart!, 8, 1);
          final end = DateTime(hint.academicYearStart! + 1, 8, 1);
          if (!dt.isBefore(start) && dt.isBefore(end)) {
            yearCount++;
          }
        }
      }
      if (exactCount > 0) score += 90;
      if (hint.preferredYearMonths.isNotEmpty) {
        if (prefCount > 0) {
          score += 20 + (prefCount * 60) ~/ lessonDates.length;
        } else if (hint.academicYearStart != null) {
          if (yearCount == 0) {
            score -= 150;
          } else {
            score -= 80;
          }
        }
      }
    }

    if (hint.halfTag == null && hint.exactYearMonth == null) {
      final ref = nowForTiebreak ?? DateTime.now();
      final curYm = '${ref.year}-${ref.month.toString().padLeft(2, '0')}';
      if (normMonths.contains(curYm)) {
        score += 15;
      }
    }
    return score;
  }

  static bool isCatalogueMismatchedWithHint(
    List<Map<String, dynamic>> catalogue,
    ZhiyunSemesterHint hint, {
    Map<String, dynamic>? meta,
  }) {
    if (isCourseOffShelfMeta(meta)) return true;
    if (hint.halfTag == null && hint.academicYearStart == null) return false;
    final lessonDates = <DateTime>[];
    for (final item in catalogue) {
      final dt = _extractLessonDateFromItem(item);
      if (dt != null) lessonDates.add(dt);
    }
    final title = meta?['title']?.toString() ?? '';
    final termName = meta?['term_name']?.toString();
    if (lessonDates.isEmpty && (termName == null || termName.isEmpty)) {
      return false;
    }
    return scoreSemesterMatch(
          hint,
          title: title,
          termName: termName,
          lessonDates: lessonDates,
          meta: meta,
        ) <
        0;
  }

  static List<String> _buildScopedCidKeys({
    required String cleaned,
    required String courseName,
    required String normalized,
    required String core,
    required String coreNormalized,
    String? courseCode,
    String? scopeKey,
  }) {
    final keys = <String>[];
    if (courseCode != null && courseCode.isNotEmpty) {
      if (scopeKey != null && scopeKey.isNotEmpty) {
        keys.add('${courseCode}__$scopeKey');
      }
      keys.add(courseCode);
    }
    if (scopeKey != null && scopeKey.isNotEmpty) {
      keys.add('${cleaned}__$scopeKey');
      if (core.isNotEmpty && core != cleaned) {
        keys.add('${core}__$scopeKey');
      }
    }
    keys.addAll([
      cleaned,
      courseName,
      normalized,
      if (core.isNotEmpty) core,
      if (coreNormalized.isNotEmpty) coreNormalized,
    ]);
    return keys;
  }

  static void _cacheResolvedCourseId(
    String courseId, {
    required String cleaned,
    required String courseName,
    required String normalized,
    required String core,
    required String coreNormalized,
    String? courseCode,
    String? scopeKey,
    bool persistToBox = false,
  }) {
    final box = persistToBox ? _getHiveBox() : null;
    if (courseCode != null && courseCode.isNotEmpty) {
      if (scopeKey != null && scopeKey.isNotEmpty) {
        final k = '${courseCode}__$scopeKey';
        _userCourseIds[k] = courseId;
        box?.put('zhiyun_cid_$k', courseId);
      }
      _userCourseIds[courseCode] = courseId;
      box?.put('zhiyun_cid_$courseCode', courseId);
    }
    if (scopeKey != null && scopeKey.isNotEmpty) {
      final scKey = '${cleaned}__$scopeKey';
      _userCourseIds[scKey] = courseId;
      box?.put('zhiyun_cid_$scKey', courseId);
      if (core.isNotEmpty && core != cleaned) {
        final coreKey = '${core}__$scopeKey';
        _userCourseIds[coreKey] = courseId;
        box?.put('zhiyun_cid_$coreKey', courseId);
      }
    } else {
      _userCourseIds[cleaned] = courseId;
      _userCourseIds[courseName] = courseId;
      _userCourseIds[normalized] = courseId;
      if (core.isNotEmpty) _userCourseIds[core] = courseId;
      if (coreNormalized.isNotEmpty) _userCourseIds[coreNormalized] = courseId;
      box?.put('zhiyun_cid_$cleaned', courseId);
      box?.put('zhiyun_cid_$courseName', courseId);
      box?.put('zhiyun_cid_$normalized', courseId);
      if (core.isNotEmpty) box?.put('zhiyun_cid_$core', courseId);
    }
  }

  static String? _manualCourseId(
    String courseName, {
    String? courseCode,
    ZhiyunSemesterHint? hint,
  }) {
    final box = _getHiveBox();
    if (box == null) return null;
    final cleaned = cleanCourseName(courseName);
    final normalized = normalizeCourseName(courseName);
    final core = extractCoreCourseName(courseName);
    final keys = _buildScopedCidKeys(
      cleaned: cleaned,
      courseName: courseName,
      normalized: normalized,
      core: core,
      coreNormalized: normalizeCourseName(core),
      courseCode: courseCode,
      scopeKey: hint?.scopeKey,
    );
    for (final key in keys) {
      final id = box.get('zhiyun_manual_cid_$key')?.toString().trim();
      if (id != null && id.isNotEmpty) return id;
    }
    return null;
  }

  static void _ensureCacheSchemaUpgraded() {
    final box = _getHiveBox();
    if (box == null) return;
    if (box.get('zhiyun_cache_schema_v') == _kCacheSchemaVersion) return;

    final staleKeys = <dynamic>[];
    for (final key in box.keys) {
      if (key is String &&
          (key == 'zhiyun_token' ||
              key == 'zhiyun_raw_token_cookie' ||
              key == 'zhiyun_cookie_header' ||
              key == 'zhiyun_my_courses' ||
              key == 'zhiyun_my_courses_time' ||
              key == 'zhiyun_my_sessions' ||
              key.startsWith('zhiyun_cid_') ||
              key.startsWith('zhiyun_cat_') ||
              key.startsWith('zhiyun_meta_') ||
              key.startsWith('zhiyun_last_played_'))) {
        staleKeys.add(key);
      }
    }
    for (final key in staleKeys) {
      box.delete(key);
    }
    _userCourseIds.clear();
    _knownSubIds.clear();
    _catalogueCache.clear();
    _catalogueCacheTime.clear();
    _courseDetailMetaCache.clear();
    _lessonAvailabilityCache.clear();
    _liveSubItemCache.clear();
    _cachedZhiyunToken = null;
    _cachedRawTokenCookie = null;
    _cachedZhiyunCookieHeader = null;
    _lastTokenVerifiedAt = null;
    box.put('zhiyun_cache_schema_v', _kCacheSchemaVersion);
  }

  /// 查询指定课程的智云 course_id
  /// 优先级：1. 用户显式手动绑定 > 2. 动态匹配用户“我的课程”（按目标学期/半学期智能分流） > 3. 内存运行时缓存 > 4. 历史缓存
  static String? getKnownCourseId(
    String courseName, {
    String? courseCode,
    String? teacher,
    List<String>? candidateTeachers,
    Course? course,
    String? semesterName,
    String? preferredHalfTag,
    DateTime? targetDate,
  }) {
    final cleaned = cleanCourseName(courseName);
    final normalized = normalizeCourseName(courseName);
    final core = extractCoreCourseName(courseName);
    final coreNormalized = normalizeCourseName(core);
    final effectiveCode = courseCode ?? course?.id;
    final hint = inferSemesterHint(
      course: course,
      courseCode: effectiveCode,
      courseName: courseName,
      semesterName: semesterName,
      preferredHalfTag: preferredHalfTag,
      targetDate: targetDate,
    );

    // 0. 特殊历史脏数据清洗：如果是思想文化素养/素质类课程，清除错误绑定的 86975
    if (cleaned.contains('思想文化素养') || cleaned.contains('思想素质')) {
      final box = _getHiveBox();
      final savedCid =
          box?.get('zhiyun_cid_$cleaned')?.toString() ??
          box?.get('zhiyun_cid_$courseName')?.toString() ??
          box?.get('zhiyun_cid_$normalized')?.toString() ??
          box?.get('zhiyun_cid_$core')?.toString() ??
          box?.get('zhiyun_cid_$coreNormalized')?.toString();
      if (savedCid == '86975') {
        box?.delete('zhiyun_cid_$cleaned');
        box?.delete('zhiyun_cid_$courseName');
        box?.delete('zhiyun_cid_$normalized');
        box?.delete('zhiyun_cid_$core');
        box?.delete('zhiyun_cid_$coreNormalized');
        box?.put('zhiyun_unbind_$cleaned', true);
        box?.put('zhiyun_unbind_$courseName', true);
        box?.put('zhiyun_unbind_$normalized', true);
        _userCourseIds.remove(cleaned);
        _userCourseIds.remove(courseName);
        _userCourseIds.remove(normalized);
        _userCourseIds.remove(core);
        _userCourseIds.remove(coreNormalized);
        return null;
      }
    }

    // 1. 若用户主动解绑过该课程，且未显式重新绑定，坚决返回 null
    if (isExplicitlyUnbound(courseName, courseCode: effectiveCode)) {
      return null;
    }

    final box = _getHiveBox();
    final scopedKeys = _buildScopedCidKeys(
      cleaned: cleaned,
      courseName: courseName,
      normalized: normalized,
      core: core,
      coreNormalized: coreNormalized,
      courseCode: effectiveCode,
      scopeKey: hint.scopeKey,
    );

    // 2. 检查用户显式手动绑定 (例如在弹窗中手动输入的 ID)
    if (box != null) {
      for (final k in scopedKeys) {
        final manualCid = box.get('zhiyun_manual_cid_$k');
        if (manualCid != null && manualCid.toString().isNotEmpty) {
          return manualCid.toString();
        }
      }
    }

    // 整合所有教师候选
    final allTeachers = <String>{};
    if (teacher != null && teacher.trim().isNotEmpty) {
      allTeachers.add(teacher.trim());
    }
    if (candidateTeachers != null) {
      for (final t in candidateTeachers) {
        if (t.trim().isNotEmpty) allTeachers.add(t.trim());
      }
    }

    // 3. 核心：从用户专属“我的课程”列表中按目标学年与秋/冬/春/夏半学期动态智能匹配
    final myCourses = getMySyncedCourses();
    final myCourseById = <String, Map<String, dynamic>>{};
    for (final item in myCourses) {
      final cid = item['course_id']?.toString() ?? '';
      if (cid.isNotEmpty) myCourseById[cid] = item;
    }

    if (myCourses.isNotEmpty) {
      final matchingCourses = <Map<String, dynamic>>[];
      for (final item in myCourses) {
        final tTitle = item['course_title']?.toString() ?? '';
        final tCid = item['course_id']?.toString() ?? '';
        if (tCid.isNotEmpty && matchesCourseName(courseName, tTitle)) {
          if (isCourseOffShelfMeta(item) ||
              isCourseOffShelfMeta(_courseDetailMetaCache[tCid])) {
            continue;
          }
          matchingCourses.add(item);
        }
      }

      if (matchingCourses.isNotEmpty) {
        Map<String, dynamic>? bestItem;
        int bestScore = -1;

        for (final item in matchingCourses) {
          int score = 10;
          final tCid = item['course_id']?.toString() ?? '';
          final tTitle = item['course_title']?.toString() ?? '';
          final tTeacher = item['teacher']?.toString() ?? '';
          final tTerm =
              item['term_name']?.toString() ??
              _courseDetailMetaCache[tCid]?['term_name']?.toString();

          if (allTeachers.isNotEmpty && tTeacher.isNotEmpty) {
            for (final t in allTeachers) {
              if (tTeacher.contains(t) || t.contains(tTeacher)) {
                score += 50;
                break;
              }
            }
          }

          score += scoreSemesterMatch(
            hint,
            title: tTitle,
            termName: tTerm,
            activeMonths: item['active_months'] as List?,
            meta: _courseDetailMetaCache[tCid] ?? item,
          );

          if (score > bestScore) {
            bestScore = score;
            bestItem = item;
          }
        }

        if (bestItem != null && bestScore >= 0) {
          final bestCid = bestItem['course_id']?.toString() ?? '';
          if (bestCid.isNotEmpty) {
            _cacheResolvedCourseId(
              bestCid,
              cleaned: cleaned,
              courseName: courseName,
              normalized: normalized,
              core: core,
              coreNormalized: coreNormalized,
              courseCode: effectiveCode,
              scopeKey: hint.scopeKey,
            );
            return bestCid;
          }
        }
      }
    }

    bool isCompatibleCachedCid(String cidStr, {required bool isScoped}) {
      if (isCourseOffShelfMeta(_courseDetailMetaCache[cidStr])) return false;
      if (isScoped) return true;
      final item = myCourseById[cidStr];
      if (item == null) return true;
      if (isCourseOffShelfMeta(item)) return false;
      final s = scoreSemesterMatch(
        hint,
        title: item['course_title']?.toString() ?? '',
        termName: item['term_name']?.toString(),
        activeMonths: item['active_months'] as List?,
        meta: item,
      );
      return s >= 0;
    }

    // 4. 检查内存缓存（优先精确作用域 Key，兼容旧裸 Key 时校验学期不冲突）
    for (final k in scopedKeys) {
      final cachedCid = _userCourseIds[k];
      if (cachedCid != null && cachedCid.isNotEmpty) {
        final isScoped =
            k.contains('__') || (effectiveCode != null && k == effectiveCode);
        if (isCompatibleCachedCid(cachedCid, isScoped: isScoped)) {
          return cachedCid;
        }
      }
    }

    // 5. 兜底检查持久化存储
    if (box != null) {
      for (final k in scopedKeys) {
        final savedCid = box.get('zhiyun_cid_$k');
        if (savedCid != null && savedCid.toString().isNotEmpty) {
          final cidStr = savedCid.toString();
          final isScoped =
              k.contains('__') || (effectiveCode != null && k == effectiveCode);
          if (isCompatibleCachedCid(cidStr, isScoped: isScoped)) {
            _userCourseIds[k] = cidStr;
            return cidStr;
          }
        }
      }
    }

    return null;
  }

  /// 通过智云课堂检索接口在线精准搜索匹配课程 ID，并校验课程下架状态与学年/半学期
  static Future<String?> searchCourseOnline({
    required String courseName,
    String? teacher,
    HttpClient? httpClient,
    Course? course,
    String? courseCode,
    String? semesterName,
    String? preferredHalfTag,
    DateTime? targetDate,
  }) async {
    final effectiveCode = courseCode ?? course?.id;
    // 若已被显式解绑，跳过在线检索
    if (isExplicitlyUnbound(courseName, courseCode: effectiveCode)) return null;

    var token = await ensureValidToken();
    if (token == null || token.isEmpty) return null;

    final cleaned = cleanCourseName(courseName);
    final normalized = normalizeCourseName(courseName);
    final coreName = extractCoreCourseName(courseName);
    final coreNormalized = normalizeCourseName(coreName);
    final hint = inferSemesterHint(
      course: course,
      courseCode: effectiveCode,
      courseName: courseName,
      semesterName: semesterName,
      preferredHalfTag: preferredHalfTag,
      targetDate: targetDate,
    );

    final client = httpClient ?? createHttpClient();
    try {
      final account = _getCachedAccount();
      final userId = _getCachedUserId();

      // 候选标题：先查 cleanCourseName，若不同再查 extractCoreCourseName（例如 军事理论(网络) -> 军事理论）
      final titleCandidates = <String>[cleaned];
      if (coreName.isNotEmpty && coreName != cleaned) {
        titleCandidates.add(coreName);
      }

      // 提取主讲教师名（智云 realname 参数不支持多个教师拼接，如 '张三,李四' 会导致 0 结果）
      String? singleTeacher;
      if (teacher != null && teacher.trim().isNotEmpty) {
        final parts = teacher
            .trim()
            .split(RegExp(r'[,，/、\s+]'))
            .where((s) => s.isNotEmpty)
            .toList();
        if (parts.isNotEmpty) {
          singleTeacher = parts.first;
        }
      }

      final seenCids = <String>{};
      final rawCandidates = <Map<String, dynamic>>[];
      var refreshedAuthOnce = false;

      Future<Map<String, dynamic>?> fetchSearchJson(
        Uri uri, {
        Map<String, String>? extraHeaders,
      }) async {
        Future<(int, String)> doGet(String? tk) async {
          final req = await client.getUrl(uri);
          req.followRedirects = false;
          _applyZhiyunApiHeaders(req, tk, extraHeaders: extraHeaders);
          final resp = await req.close().timeout(const Duration(seconds: 6));
          _syncServerClockFromResponse(resp);
          final body = await resp.transform(utf8.decoder).join();
          return (resp.statusCode, body);
        }

        var (status, body) = await doGet(token);
        if (_isAuthErrorResponse(status, body) && !refreshedAuthOnce) {
          refreshedAuthOnce = true;
          token = await ensureValidToken(forceRefresh: true);
          if (token != null && token!.isNotEmpty) {
            (status, body) = await doGet(token);
          }
        }
        if (status != 200 || _isAuthErrorResponse(status, body)) return null;
        try {
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) return decoded;
          if (decoded is Map) return Map<String, dynamic>.from(decoded);
        } catch (_) {}
        return null;
      }

      void collectSearchItems(List list) {
        for (final item in list) {
          if (item is! Map) continue;
          final cid = item['course_id']?.toString() ?? item['id']?.toString();
          final title =
              (item['title'] ?? item['course_title'] ?? item['course_name'] ?? '')
                  .toString();
          if (cid == null || cid.isEmpty || !seenCids.add(cid)) {
            continue;
          }
          if (!matchesCourseName(courseName, title)) continue;
          if (isCourseOffShelfMeta(item)) continue;

          int preScore = 10;
          final itemTeacher =
              (item['realname'] ??
                      item['teacher_name'] ??
                      item['teacher'] ??
                      '')
                  .toString();
          if (teacher != null &&
              teacher.trim().isNotEmpty &&
              itemTeacher.isNotEmpty &&
              (itemTeacher.contains(teacher.trim()) ||
                  teacher.trim().contains(itemTeacher) ||
                  (singleTeacher != null &&
                      itemTeacher.contains(singleTeacher)))) {
            preScore += 50;
          }
          final termName =
              (item['term_name'] ?? item['semester_name'])?.toString();
          preScore += scoreSemesterMatch(
            hint,
            title: title,
            termName: termName,
            meta: item,
          );
          rawCandidates.add({
            'cid': cid,
            'title': title,
            'teacher': itemTeacher,
            'term_name': termName,
            'preScore': preScore,
          });
        }
      }

      for (final titleKeyword in titleCandidates) {
        final teacherCandidates = <String?>[];
        if (singleTeacher != null && singleTeacher.isNotEmpty) {
          teacherCandidates.add(singleTeacher);
        }
        teacherCandidates.add(null);

        for (final t in teacherCandidates) {
          final uri = Uri.parse(
            '$_kZhiyunBaseUrl/pptnote/v1/searchlist?tenant_id=$_kTenantCode'
            '&user_id=${userId ?? ''}'
            '&user_name=${account ?? ''}'
            '&page=1&per_page=30'
            '&title=${Uri.encodeComponent(titleKeyword)}'
            '${t != null && t.isNotEmpty ? '&realname=${Uri.encodeComponent(t)}' : ''}'
            '&trans=&tenant_code=$_kTenantCode'
            '&randomKey=${DateTime.now().millisecondsSinceEpoch}',
          );

          final json = await fetchSearchJson(uri);
          if (json != null && (json['code'] == 0 || json['code'] == '0')) {
            final total = json['total'];
            final list = total is Map ? total['list'] : null;
            if (list is List && list.isNotEmpty) {
              collectSearchItems(list);
            }
          }
        }

        // 若旧版 /pptnote/v1/searchlist 返回为空或受限，补充查询新版前端多维检索接口 get-course-list
        if (rawCandidates.isEmpty) {
          final multiSearchUris = <Uri>[
            Uri.parse(
              '$_kZhiyunApiBaseUrl/courseapi/v3/multi-search/get-course-list'
              '?title=${Uri.encodeComponent(titleKeyword)}'
              '&page=1&per_page=30&tenant=$_kTenantCode',
            ),
            Uri.parse(
              '$_kZhiyunBaseUrl/courseapi/v3/multi-search/get-course-list'
              '?title=${Uri.encodeComponent(titleKeyword)}'
              '&page=1&per_page=30&tenant=$_kTenantCode',
            ),
          ];
          for (final msUri in multiSearchUris) {
            final json = await fetchSearchJson(
              msUri,
              extraHeaders: {'tenant-id': _cachedZhiyunTenantId ?? _kTenantCode},
            );
            if (json != null && (json['code'] == 0 || json['code'] == '0')) {
              final data = json['data'];
              final list = data is Map
                  ? (data['list'] ?? data['courses'])
                  : (data is List ? data : json['list']);
              if (list is List && list.isNotEmpty) {
                collectSearchItems(list);
                break;
              }
            }
          }
        }
      }

      if (rawCandidates.isEmpty) return null;

      rawCandidates.sort((a, b) {
        final sCmp = (b['preScore'] as int).compareTo(a['preScore'] as int);
        if (sCmp != 0) return sCmp;
        final idA = int.tryParse(a['cid'] as String) ?? 0;
        final idB = int.tryParse(b['cid'] as String) ?? 0;
        return idB.compareTo(idA);
      });

      String? bestCid;
      int bestScore = -1;
      for (final cand in rawCandidates.take(8)) {
        final cid = cand['cid'] as String;
        final catalogue = await fetchCourseCatalogue(cid);
        final meta = _courseDetailMetaCache[cid];
        if (isCourseOffShelfMeta(meta)) continue;

        final lessonDates = <DateTime>[];
        for (final item in catalogue) {
          final dt = _extractLessonDateFromItem(item);
          if (dt != null) lessonDates.add(dt);
        }

        final teacherHit =
            cand['teacher']?.toString().isNotEmpty == true &&
            teacher != null &&
            teacher.trim().isNotEmpty &&
            ((cand['teacher'] as String).contains(teacher.trim()) ||
                teacher.trim().contains(cand['teacher'] as String) ||
                (singleTeacher != null &&
                    (cand['teacher'] as String).contains(singleTeacher)));
        int finalScore =
            10 +
            (teacherHit ? 50 : 0) +
            scoreSemesterMatch(
              hint,
              title: meta?['title']?.toString().isNotEmpty == true
                  ? meta!['title'].toString()
                  : cand['title'].toString(),
              termName:
                  meta?['term_name']?.toString() ??
                  cand['term_name']?.toString(),
              lessonDates: lessonDates,
              meta: meta,
            );
        if (catalogue.isNotEmpty) finalScore += 5;

        if (finalScore > bestScore) {
          bestScore = finalScore;
          bestCid = cid;
        }
      }

      if (bestCid != null && bestScore >= 0) {
        _cacheResolvedCourseId(
          bestCid,
          cleaned: cleaned,
          courseName: courseName,
          normalized: normalized,
          core: coreName,
          coreNormalized: coreNormalized,
          courseCode: effectiveCode,
          scopeKey: hint.scopeKey,
          persistToBox: true,
        );
        return bestCid;
      }
    } catch (e) {
      debugPrint('[ZhiyunService] 在线检索课程失败 ($courseName): $e');
    } finally {
      if (httpClient == null) {
        client.close(force: true);
      }
    }
    return null;
  }

  /// 保存课程的最近观看/播放记录（断点记忆，支持按 courseCode/scopeKey 隔离秋冬同门课程）
  static Future<void> saveLastWatchedReplay({
    required String courseName,
    required String lessonTitle,
    required String livingroomUrl,
    String? courseId,
    String? subId,
    String? courseCode,
    String? scopeKey,
  }) async {
    try {
      final box = _getHiveBox();
      final record = {
        'courseName': courseName,
        'lessonTitle': lessonTitle,
        'livingroomUrl': livingroomUrl,
        'courseId': courseId,
        'subId': subId,
        'courseCode': courseCode,
        'timestamp': DateTime.now().toIso8601String(),
      };
      final cleaned = cleanCourseName(courseName);
      final jsonStr = jsonEncode(record);
      if (courseCode != null && courseCode.isNotEmpty) {
        await box?.put('zhiyun_last_played_code_$courseCode', jsonStr);
      }
      if (scopeKey != null && scopeKey.isNotEmpty) {
        await box?.put('zhiyun_last_played_${cleaned}__$scopeKey', jsonStr);
      } else {
        await box?.put('zhiyun_last_played_$cleaned', jsonStr);
      }
      if (courseId != null && courseId.isNotEmpty) {
        await box?.put('zhiyun_last_played_cid_$courseId', jsonStr);
      }
    } catch (e) {
      debugPrint('[ZhiyunService] 保存播放进度异常: $e');
    }
  }

  /// 获取课程的最近观看记录
  static Map<String, dynamic>? getLastWatchedReplay({
    required String courseName,
    String? courseId,
    String? courseCode,
    String? scopeKey,
  }) {
    try {
      final box = _getHiveBox();
      final cleaned = cleanCourseName(courseName);
      String? raw;
      if (courseId != null && courseId.isNotEmpty) {
        raw ??= box?.get('zhiyun_last_played_cid_$courseId')?.toString();
      }
      if (courseCode != null && courseCode.isNotEmpty) {
        raw ??= box?.get('zhiyun_last_played_code_$courseCode')?.toString();
      }
      if (scopeKey != null && scopeKey.isNotEmpty) {
        raw ??= box
            ?.get('zhiyun_last_played_${cleaned}__$scopeKey')
            ?.toString();
      }
      raw ??= box?.get('zhiyun_last_played_$cleaned')?.toString();
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        final map = decoded is Map<String, dynamic>
            ? decoded
            : (decoded is Map ? Map<String, dynamic>.from(decoded) : null);
        if (map != null) {
          final recCid = map['courseId']?.toString();
          if (courseId != null &&
              courseId.isNotEmpty &&
              recCid != null &&
              recCid.isNotEmpty &&
              recCid != courseId) {
            return null;
          }
          return map;
        }
      }
    } catch (e) {
      debugPrint('[ZhiyunService] 读取播放进度异常: $e');
    }
    return null;
  }

  /// 获取指定课程的课节回放目录（优先内存缓存，其次本地 Hive 离线缓存，网络失败时优雅降级）
  static Future<List<Map<String, dynamic>>> fetchCourseCatalogue(
    String courseId, {
    bool forceRefresh = false,
  }) async {
    _ensureCacheSchemaUpgraded();
    final cached = _catalogueCache[courseId];
    final cacheTime = _catalogueCacheTime[courseId];
    if (!forceRefresh &&
        cached != null &&
        cacheTime != null &&
        DateTime.now().difference(cacheTime) < const Duration(minutes: 15)) {
      return cached;
    }

    // 检查本地 Hive 离线持久化缓存
    final box = _getHiveBox();
    List<Map<String, dynamic>>? hiveCached;
    if (box != null) {
      final rawMeta = box.get('zhiyun_meta_$courseId')?.toString();
      if (rawMeta != null && rawMeta.isNotEmpty) {
        try {
          final decodedMeta = jsonDecode(rawMeta);
          if (decodedMeta is Map) {
            _courseDetailMetaCache[courseId] = Map<String, dynamic>.from(
              decodedMeta,
            );
          }
        } catch (_) {}
      }
      final raw = box.get('zhiyun_cat_$courseId')?.toString();
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            hiveCached = decoded
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList();
            if (hiveCached.isNotEmpty) {
              _catalogueCache[courseId] = hiveCached;
              _registerSubIdsFromList(courseId, hiveCached);
            }
          }
        } catch (_) {}
      }
    }

    final client = createHttpClient();
    try {
      var token = await ensureValidToken();
      var refreshedAuthOnce = false;

      Future<Map<String, dynamic>?> fetchCatalogueJson(Uri uri) async {
        Future<(int, String)> doGet(String? tk) async {
          final req = await client.getUrl(uri);
          req.followRedirects = false;
          _applyZhiyunApiHeaders(req, tk);
          final resp = await req.close().timeout(const Duration(seconds: 8));
          _syncServerClockFromResponse(resp);
          final body = await resp.transform(utf8.decoder).join();
          return (resp.statusCode, body);
        }

        var (status, body) = await doGet(token);
        if (_isAuthErrorResponse(status, body) && !refreshedAuthOnce) {
          refreshedAuthOnce = true;
          token = await ensureValidToken(forceRefresh: true);
          if (token != null && token!.isNotEmpty) {
            (status, body) = await doGet(token);
          }
        }
        if (status != 200 || _isAuthErrorResponse(status, body)) return null;
        try {
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) return decoded;
          if (decoded is Map) return Map<String, dynamic>.from(decoded);
        } catch (_) {}
        return null;
      }

      List<Map<String, dynamic>> cacheAndReturn(
        List<Map<String, dynamic>> list,
      ) {
        _catalogueCache[courseId] = list;
        _catalogueCacheTime[courseId] = DateTime.now();
        _registerSubIdsFromList(courseId, list);
        if (box != null) {
          box.put('zhiyun_cat_$courseId', jsonEncode(list));
          box.put('zhiyun_cat_time_$courseId', DateTime.now().toIso8601String());
        }
        return list;
      }

      final account = _getCachedAccount();

      // 1. 优先尝试 get-course-detail 接口 (兼容嵌套字典 sub_list、扁平数组 sub_list 与 auto_chapter/origin_sub_list)
      final detailBases = <String>[_kZhiyunApiBaseUrl, _kZhiyunBaseUrl];
      for (final base in detailBases) {
        try {
          final detailUri = Uri.parse(
            '$base/courseapi/v3/multi-search/get-course-detail?course_id=$courseId&sub_type=${account != null ? '&student=$account' : ''}',
          );
          final json = await fetchCatalogueJson(detailUri);
          if (json != null &&
              (json['code'] == 0 ||
                  json['code'] == '0' ||
                  json['success'] == true)) {
            final data = json['data'] ?? json['result'];
            if (data is Map) {
              final publishVal = data['publish']?.toString().trim();
              final showVal = data['show']?.toString().trim();
              final isOffShelf =
                  publishVal == '2' || showVal?.toLowerCase() == 'no';
              final metaMap = <String, dynamic>{
                'course_id': courseId,
                'title': (data['title'] ?? data['course_name'] ?? '').toString(),
                'teacher':
                    (data['realname'] ??
                            data['teacher_name'] ??
                            data['teacher'] ??
                            '')
                        .toString(),
                'term_name':
                    (data['term_name'] ?? data['semester_name'] ?? '')
                        .toString(),
                if (publishVal != null) 'publish': publishVal,
                if (showVal != null) 'show': showVal,
                'is_off_shelf': isOffShelf,
              };
              _courseDetailMetaCache[courseId] = metaMap;
              box?.put('zhiyun_meta_$courseId', jsonEncode(metaMap));
            }
            final list = extractCatalogueItemsFromDetailData(
              data,
              knownCourseId: courseId,
            );
            if (list.isNotEmpty) {
              return cacheAndReturn(list);
            }
          }
        } catch (_) {}
      }

      // 2. 备用尝试 /courseapi/v2/course/catalogue (优先 yjapi，其次 classroom)
      for (final base in detailBases) {
        try {
          final catUri = Uri.parse(
            '$base/courseapi/v2/course/catalogue?course_id=$courseId',
          );
          final json2 = await fetchCatalogueJson(catUri);
          if (json2 != null) {
            final rawData =
                (json2['result'] is Map ? json2['result']['data'] : null) ??
                json2['data'] ??
                json2['list'];
            final list = extractCatalogueItemsFromDetailData(
              rawData,
              knownCourseId: courseId,
            );
            if (list.isNotEmpty) {
              return cacheAndReturn(list);
            }
          }
        } catch (_) {}
      }

      // 3. 兜底尝试新版排课列表接口 search-live-course-list (schedule 与 course-live 双路由)
      final scheduleFallbacks = <Uri>[
        Uri.parse(
          '$_kZhiyunApiBaseUrl/courseapi/v2/schedule/search-live-course-list'
          '?course_id=$courseId&show_all=1&show_delete=1&with_sub_duration=1&start_at_asc=1',
        ),
        Uri.parse(
          '$_kZhiyunApiBaseUrl/courseapi/v2/course-live/search-live-course-list'
          '?all=1&course_id=$courseId&with_sub_data=1&with_room_data=1&show_all=1&show_delete=2',
        ),
      ];
      for (final fbUri in scheduleFallbacks) {
        try {
          final fbJson = await fetchCatalogueJson(fbUri);
          if (fbJson == null) continue;
          final extracted = _extractSubItemsFromResponse(fbJson)
              .where((item) {
                final cid = item['course_id']?.toString() ?? '';
                final sid = item['sub_id']?.toString() ?? '';
                return (cid.isEmpty || cid == courseId) &&
                    sid.isNotEmpty &&
                    sid != courseId;
              })
              .toList();
          if (extracted.isNotEmpty) {
            return cacheAndReturn(extracted);
          }
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[ZhiyunService] 获取课程目录异常 (courseId=$courseId): $e，尝试降级到离线缓存');
    } finally {
      client.close(force: true);
    }

    // 弱网或请求失败时，优先返回离线缓存，确保课程课次依然可见
    return cached ?? hiveCached ?? const [];
  }

  /// 从 get-course-detail / catalogue 的 data 载荷中提取并归一化全部课节列表：
  /// 完整兼容智云前端三种目录形态：
  /// 1. auto_chapter=true 时，origin_sub_list 为课节数组 + sub_list 为按年月周/章节分组的字典；
  /// 2. auto_chapter=false 时，sub_list 本身为扁平课节/章节数组；
  /// 3. 旧版嵌套字典 sub_list (year -> month -> week -> list) 或 data.list 数组。
  static List<Map<String, dynamic>> extractCatalogueItemsFromDetailData(
    dynamic data, {
    String? knownCourseId,
  }) {
    final result = <Map<String, dynamic>>[];
    final indexBySubId = <String, int>{};

    bool isChapterNode(Map m) =>
        m['type']?.toString().trim().toLowerCase() == 'chapter';

    bool looksLikeDirectLessonMap(Map m) {
      if (isChapterNode(m)) return false;
      return m.containsKey('sub_id') ||
          m.containsKey('subId') ||
          m.containsKey('sub_status') ||
          m.containsKey('start_at') ||
          m.containsKey('class_begin') ||
          m.containsKey('course_begin') ||
          m.containsKey('sub_title') ||
          m.containsKey('save_playback') ||
          m.containsKey('playback') ||
          m.containsKey('sub_content') ||
          m.containsKey('final_sub_setting') ||
          (m.containsKey('id') &&
              (m.containsKey('type') ||
                  m.containsKey('title') ||
                  m.containsKey('status')));
    }

    void addOrMergeLesson(Map raw) {
      if (isChapterNode(raw)) return;
      final norm = _normalizeCatalogueItem(raw, knownCourseId: knownCourseId);
      final sid = norm['sub_id']?.toString() ?? '';
      if (sid.isNotEmpty) {
        final existingIdx = indexBySubId[sid];
        if (existingIdx != null) {
          final existing = result[existingIdx];
          // 合并补充字段（如 origin_sub_list 与 sub_list 互补的 sub_status / playback / start_at）
          final merged = <String, dynamic>{...existing};
          for (final entry in norm.entries) {
            final cur = merged[entry.key];
            if (cur == null ||
                (cur is String && cur.trim().isEmpty) ||
                (!checkHasReplay(item: existing) &&
                    checkHasReplay(item: norm) &&
                    (entry.key == 'sub_status' ||
                        entry.key == 'status' ||
                        entry.key == 'status_label' ||
                        entry.key == 'playback' ||
                        entry.key == 'save_playback'))) {
              merged[entry.key] = entry.value;
            }
          }
          result[existingIdx] = merged;
          return;
        }
        indexBySubId[sid] = result.length;
      }
      result.add(norm);
    }

    void walkNode(dynamic node, [int depth = 0]) {
      if (node == null || depth > 8) return;
      if (node is List) {
        for (final el in node) {
          walkNode(el, depth + 1);
        }
        return;
      }
      if (node is! Map) return;

      if (isChapterNode(node)) {
        for (final childKey in const [
          'child',
          'children',
          'sub_list',
          'subs',
          'list',
          'items',
        ]) {
          if (node[childKey] != null) {
            walkNode(node[childKey], depth + 1);
          }
        }
        return;
      }

      if (looksLikeDirectLessonMap(node)) {
        addOrMergeLesson(node);
        return;
      }

      // 分组字典（如 year -> month -> week -> list 或任意层级分组）
      for (final val in node.values) {
        if (val is Map || val is List) {
          walkNode(val, depth + 1);
        }
      }
    }

    if (data is List) {
      walkNode(data);
      return result;
    }
    if (data is! Map) return result;

    // 1. auto_chapter 开启时，origin_sub_list 包含完整原始课节数组
    if (data['origin_sub_list'] != null) {
      walkNode(data['origin_sub_list']);
    }
    // 2. sub_list 既可能是数组（auto_chapter=false），也可能是嵌套年月周字典（auto_chapter=true）
    if (data['sub_list'] != null) {
      walkNode(data['sub_list']);
    }
    // 3. 兼容手动章节 capList、正在直播节点 courseLiveObj 以及 list / subs 等备用字段
    for (final extraKey in const [
      'capList',
      'cap_list',
      'courseLiveObj',
      'course_live_obj',
      'list',
      'subs',
    ]) {
      if (data[extraKey] != null) {
        walkNode(data[extraKey]);
      }
    }
    return result;
  }

  /// 递归解析 sub_list 结构（兼容 year -> month -> week -> list 及任意嵌套分组/扁平列表）
  static void _extractSubList(
    Map subListMap,
    List<Map<String, dynamic>> target, {
    String? knownCourseId,
  }) {
    target.addAll(
      extractCatalogueItemsFromDetailData(
        {'sub_list': subListMap},
        knownCourseId: knownCourseId,
      ),
    );
  }

  /// 从任意接口响应（嵌套 sub_list 字典、course/sub_list 或扁平列表）提取并归一化课节列表
  static List<Map<String, dynamic>> _extractSubItemsFromResponse(
    dynamic decoded,
  ) => extractSubItemsFromResponse(decoded);

  /// 公开测试/调用入口：从任意接口响应提取并归一化课节列表
  static List<Map<String, dynamic>> extractSubItemsFromResponse(
    dynamic decoded,
  ) {
    final items = <Map<String, dynamic>>[];

    void addNormalized(Map raw, String inheritedCid) {
      final norm = _normalizeCatalogueItem(raw, knownCourseId: inheritedCid);
      if ((norm['course_id']?.toString() ?? '').isEmpty &&
          inheritedCid.isNotEmpty) {
        norm['course_id'] = inheritedCid;
      }
      final cidStr = norm['course_id']?.toString() ?? '';
      if (cidStr.isNotEmpty && norm['sub_id']?.toString() == cidStr) {
        norm.remove('sub_id');
      }
      items.add(norm);
    }

    void walk(dynamic node, String inheritedCid) {
      if (node is List) {
        for (final el in node) {
          walk(el, inheritedCid);
        }
        return;
      }
      if (node is! Map) return;

      // get-my-course-day 根级条目以 id 表示 course_id、sub_id 表示课节 id（两者不同且无父 course_id）
      final hasDistinctCourseAndSubId =
          node['sub_id'] != null &&
          node['id'] != null &&
          node['id'].toString().isNotEmpty &&
          node['id'].toString() != node['sub_id'].toString();
      final nodeCid =
          (node['course_id'] ??
                  ((inheritedCid.isEmpty && hasDistinctCourseAndSubId) ||
                          (node['sub_id'] == null &&
                              node['save_playback'] == null &&
                              node['mpc'] == null &&
                              node['pgc'] == null)
                      ? node['id']
                      : null))
              ?.toString() ??
          '';
      final nextCid = inheritedCid.isNotEmpty ? inheritedCid : nodeCid;

      final looksLikeLesson =
          node['sub_id'] != null ||
          node['subId'] != null ||
          node['sub_title'] != null ||
          node['sub_status'] != null ||
          node['course_subject'] != null ||
          node['final_sub_setting'] is Map ||
          node['save_playback'] != null ||
          node['mpc'] != null ||
          node['pgc'] != null ||
          node['relation_data'] != null ||
          node['class_begin'] != null ||
          node['course_begin'] != null ||
          node['start_at'] != null;
      if (looksLikeLesson) {
        addNormalized(node, nextCid);
      }

      if (node['origin_sub_list'] is List) {
        walk(node['origin_sub_list'], nextCid);
      }
      if (node['sub_list'] is Map) {
        final subTarget = <Map<String, dynamic>>[];
        _extractSubList(
          node['sub_list'] as Map,
          subTarget,
          knownCourseId: nextCid.isNotEmpty ? nextCid : null,
        );
        for (final norm in subTarget) {
          if ((norm['course_id']?.toString() ?? '').isEmpty &&
              nextCid.isNotEmpty) {
            norm['course_id'] = nextCid;
          }
          items.add(norm);
        }
      } else if (node['sub_list'] is List) {
        walk(node['sub_list'], nextCid);
      }

      // get-my-course-day 接口返回的 list 为以时段起始时间戳为键的字典，每项内含 course[]
      if (node['list'] is Map) {
        for (final slotVal in (node['list'] as Map).values) {
          walk(slotVal, nextCid);
        }
      }

      for (final key in const [
        'list',
        'subs',
        'sub_data',
        'course',
        'courses',
        'data',
        'result',
      ]) {
        if (key == 'list' && node[key] is Map) continue;
        if (node[key] != null) {
          walk(node[key], nextCid);
        }
      }
    }

    walk(decoded, '');
    return items;
  }

  /// 从课节列表中解析并自动记录日期到 sub_id 的映射
  static void _registerSubIdsFromList(
    String courseId,
    List<Map<String, dynamic>> list,
  ) {
    for (final item in list) {
      final subId = item['sub_id']?.toString();
      if (subId == null || subId.isEmpty || subId == courseId) continue;
      final dt = _extractLessonDateFromItem(item);
      if (dt != null) {
        final dKey =
            '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
        _knownSubIds['${courseId}_$dKey'] = subId;
        if (dt.hour != 0 || dt.minute != 0) {
          _knownSubIds['${courseId}_${dKey}_${dt.hour}'] = subId;
          _knownSubIds['${courseId}_${dKey}_${dt.hour}_${dt.minute}'] = subId;
        }
      } else if (item['date'] != null) {
        final dateStr = item['date'].toString().split(' ').first;
        if (dateStr.isNotEmpty) {
          _knownSubIds['${courseId}_$dateStr'] = subId;
        }
      }
    }
  }

  /// 构建智云课堂单节课回放直达 livingroom URL
  static String buildLivingroomUrl(String courseId, String subId) {
    return '$_kZhiyunBaseUrl/livingroom?course_id=$courseId&sub_id=$subId&tenant_code=$_kTenantCode';
  }

  /// 构建智云课堂整门课程详情页直达 URL（无 sub_id 时必须使用 /coursedetail，避免 /livingroom 缺参提示“课程已下架”）
  static String buildCourseDetailUrl(String courseId) {
    return '$_kZhiyunBaseUrl/coursedetail?course_id=$courseId&tenant_code=$_kTenantCode';
  }

  /// 构建智云课堂整门课程专属房间直达 URL（传入 subId 时进入直播/回放间，否则进入课程详情页）
  static String buildCourseLivingroomUrl(String courseId, {String? subId}) {
    if (subId != null && subId.isNotEmpty) {
      return buildLivingroomUrl(courseId, subId);
    }
    return buildCourseDetailUrl(courseId);
  }

  /// 构建智云课堂“我的课程”主页 URL
  static String buildMyCoursesUrl() {
    return '$_kZhiyunBaseUrl/?tenant_code=$_kTenantCode';
  }

  /// 构建智云课堂站内检索直达 URL
  static String buildSearchContentUrl(String courseName) {
    final keyword = cleanCourseName(courseName);
    return '$_kZhiyunBaseUrl/#/searchContent?title=${Uri.encodeComponent(keyword)}&tenant_code=$_kTenantCode';
  }

  /// 别名兼容
  static String buildSearchUrl(String courseName) =>
      buildSearchContentUrl(courseName);

  /// 智云课堂首页门户 URL
  static String buildPortalUrl() {
    return _kZhiyunBaseUrl;
  }

  /// 智云课堂 SSO 统一身份认证直达 URL
  static String buildSsoLoginUrl() {
    return 'https://zjuam.zju.edu.cn/cas/login?service=${Uri.encodeComponent(_kZhiyunBaseUrl)}';
  }

  /// 从用户输入的文本或直达链接中智能提取课程 course_id
  static String? extractCourseId(String input) {
    var raw = input.trim();
    if (raw.isEmpty) return null;

    // 1. 如果是完整 URL，尝试解析 URL 中的 course_id 参数
    try {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.queryParameters.containsKey('course_id')) {
        final cid = uri.queryParameters['course_id'];
        if (cid != null && RegExp(r'^\d+$').hasMatch(cid)) {
          return cid;
        }
      }
    } catch (_) {}

    // 2. 正则查找形如 course_id=12345
    final paramMatch = RegExp(
      r'course_id=(\d+)',
      caseSensitive: false,
    ).firstMatch(raw);
    if (paramMatch != null) {
      return paramMatch.group(1);
    }

    // 3. 正则查找纯数字 ID
    final digitMatch = RegExp(r'^\d+$').firstMatch(raw);
    if (digitMatch != null) {
      return digitMatch.group(0);
    }

    final embeddedDigits = RegExp(r'\b(\d{4,8})\b').firstMatch(raw);
    if (embeddedDigits != null) {
      return embeddedDigits.group(1);
    }

    return null;
  }

  /// 用户显式保存/手动绑定课程智云 ID
  static Future<void> saveCourseId(
    String courseName,
    String courseId, {
    String? courseCode,
    Course? course,
    String? semesterName,
    String? preferredHalfTag,
    DateTime? targetDate,
  }) async {
    final cleaned = cleanCourseName(courseName);
    final normalized = normalizeCourseName(courseName);
    final core = extractCoreCourseName(courseName);
    final coreNormalized = normalizeCourseName(core);
    final effectiveCode = courseCode ?? course?.id;
    final hint = inferSemesterHint(
      course: course,
      courseCode: effectiveCode,
      courseName: courseName,
      semesterName: semesterName,
      preferredHalfTag: preferredHalfTag,
      targetDate: targetDate,
    );
    final scopeKey = hint.scopeKey;

    if (effectiveCode != null && effectiveCode.isNotEmpty) {
      if (scopeKey != null && scopeKey.isNotEmpty) {
        _userCourseIds['${effectiveCode}__$scopeKey'] = courseId;
      }
      _userCourseIds[effectiveCode] = courseId;
    }
    if (scopeKey != null && scopeKey.isNotEmpty) {
      _userCourseIds['${cleaned}__$scopeKey'] = courseId;
      if (core.isNotEmpty && core != cleaned) {
        _userCourseIds['${core}__$scopeKey'] = courseId;
      }
    } else {
      _userCourseIds[cleaned] = courseId;
      _userCourseIds[courseName] = courseId;
      _userCourseIds[normalized] = courseId;
      if (core.isNotEmpty) _userCourseIds[core] = courseId;
      if (coreNormalized.isNotEmpty) _userCourseIds[coreNormalized] = courseId;
    }

    final box = _getHiveBox();
    if (box != null) {
      // 重新绑定时清除主动解绑标记
      await box.delete('zhiyun_unbind_$cleaned');
      await box.delete('zhiyun_unbind_$courseName');
      await box.delete('zhiyun_unbind_$normalized');
      if (core.isNotEmpty) await box.delete('zhiyun_unbind_$core');
      if (coreNormalized.isNotEmpty) {
        await box.delete('zhiyun_unbind_$coreNormalized');
      }
      if (effectiveCode != null && effectiveCode.isNotEmpty) {
        await box.delete('zhiyun_unbind_$effectiveCode');
      }

      if (effectiveCode != null && effectiveCode.isNotEmpty) {
        if (scopeKey != null && scopeKey.isNotEmpty) {
          await box.put(
            'zhiyun_manual_cid_${effectiveCode}__$scopeKey',
            courseId,
          );
          await box.put('zhiyun_cid_${effectiveCode}__$scopeKey', courseId);
        }
        await box.put('zhiyun_manual_cid_$effectiveCode', courseId);
        await box.put('zhiyun_cid_$effectiveCode', courseId);
      }
      if (scopeKey != null && scopeKey.isNotEmpty) {
        await box.put('zhiyun_manual_cid_${cleaned}__$scopeKey', courseId);
        await box.put('zhiyun_cid_${cleaned}__$scopeKey', courseId);
        if (core.isNotEmpty && core != cleaned) {
          await box.put('zhiyun_manual_cid_${core}__$scopeKey', courseId);
          await box.put('zhiyun_cid_${core}__$scopeKey', courseId);
        }
      } else {
        await box.put('zhiyun_manual_cid_$cleaned', courseId);
        await box.put('zhiyun_manual_cid_$courseName', courseId);
        await box.put('zhiyun_manual_cid_$normalized', courseId);
        if (core.isNotEmpty) {
          await box.put('zhiyun_manual_cid_$core', courseId);
        }

        await box.put('zhiyun_cid_$cleaned', courseId);
        await box.put('zhiyun_cid_$courseName', courseId);
        await box.put('zhiyun_cid_$normalized', courseId);
        if (core.isNotEmpty) await box.put('zhiyun_cid_$core', courseId);
        if (coreNormalized.isNotEmpty) {
          await box.put('zhiyun_cid_$coreNormalized', courseId);
        }
      }
    }
  }

  /// 用户显式解绑课程智云 ID
  static Future<void> deleteCourseId(
    String courseName, {
    String? courseCode,
    String? courseId,
    Course? course,
    String? semesterName,
    String? preferredHalfTag,
    DateTime? targetDate,
  }) async {
    final cleaned = cleanCourseName(courseName);
    final normalized = normalizeCourseName(courseName);
    final core = extractCoreCourseName(courseName);
    final coreNormalized = normalizeCourseName(core);
    final effectiveCode = courseCode ?? course?.id;
    final hint = inferSemesterHint(
      course: course,
      courseCode: effectiveCode,
      courseName: courseName,
      semesterName: semesterName,
      preferredHalfTag: preferredHalfTag,
      targetDate: targetDate,
    );
    final scopeKey = hint.scopeKey;
    final cid =
        courseId ??
        (effectiveCode != null ? _userCourseIds[effectiveCode] : null) ??
        _userCourseIds[cleaned] ??
        _userCourseIds[courseName] ??
        _userCourseIds[normalized] ??
        _userCourseIds[core] ??
        _userCourseIds[coreNormalized];
    if (cid != null) {
      _catalogueCache.remove(cid);
      _catalogueCacheTime.remove(cid);
      _courseDetailMetaCache.remove(cid);
    }

    final keysToRemove = _buildScopedCidKeys(
      cleaned: cleaned,
      courseName: courseName,
      normalized: normalized,
      core: core,
      coreNormalized: coreNormalized,
      courseCode: effectiveCode,
      scopeKey: scopeKey,
    );
    for (final k in keysToRemove) {
      _userCourseIds.remove(k);
    }

    final box = _getHiveBox();
    if (box != null) {
      for (final k in keysToRemove) {
        await box.delete('zhiyun_manual_cid_$k');
        await box.delete('zhiyun_cid_$k');
      }

      // 持久化记录用户显式解绑标记，防止后续自动搜索或后台同步再次错误关联
      if (effectiveCode != null && effectiveCode.isNotEmpty) {
        await box.put('zhiyun_unbind_$effectiveCode', true);
      } else {
        await box.put('zhiyun_unbind_$cleaned', true);
        await box.put('zhiyun_unbind_$courseName', true);
        await box.put('zhiyun_unbind_$normalized', true);
        if (core.isNotEmpty) await box.put('zhiyun_unbind_$core', true);
        if (coreNormalized.isNotEmpty) {
          await box.put('zhiyun_unbind_$coreNormalized', true);
        }
      }
    }
  }

  /// 清空智云课堂所有内存与持久化缓存（用于切换账号或注销时彻底隔离多用户数据）
  static Future<void> clearCache() async {
    _userCourseIds.clear();
    _knownSubIds.clear();
    _catalogueCache.clear();
    _catalogueCacheTime.clear();
    _courseDetailMetaCache.clear();
    _lessonAvailabilityCache.clear();
    _liveSubItemCache.clear();
    _cachedZhiyunToken = null;
    _cachedRawTokenCookie = null;
    _cachedZhiyunCookieHeader = null;
    _cachedZhiyunAccount = null;
    _cachedZhiyunUserId = null;
    _cachedSsoCookieValue = null;
    _cachedSsoCookieTime = null;
    _ssoCookieFuture = null;
    _tokenRefreshFuture = null;
    _tokenRefreshIsForced = false;
    _lastTokenVerifiedAt = null;
    _syncFuture = null;

    final box = _getHiveBox();
    if (box != null) {
      final keysToDelete = <dynamic>[];
      for (final key in box.keys) {
        if (key is String && key.startsWith('zhiyun_')) {
          keysToDelete.add(key);
        }
      }
      for (final key in keysToDelete) {
        await box.delete(key);
      }
    }
    debugPrint('[ZhiyunService] 已成功清理智云课堂所有账号缓存');
  }

  /// 同步清空智云课堂内存缓存
  static void clearCacheSync() {
    _userCourseIds.clear();
    _knownSubIds.clear();
    _catalogueCache.clear();
    _catalogueCacheTime.clear();
    _courseDetailMetaCache.clear();
    _lessonAvailabilityCache.clear();
    _liveSubItemCache.clear();
    _cachedZhiyunToken = null;
    _cachedRawTokenCookie = null;
    _cachedZhiyunCookieHeader = null;
    _cachedZhiyunAccount = null;
    _cachedZhiyunUserId = null;
    _cachedSsoCookieValue = null;
    _cachedSsoCookieTime = null;
    _ssoCookieFuture = null;
    _tokenRefreshFuture = null;
    _tokenRefreshIsForced = false;
    _lastTokenVerifiedAt = null;
    _syncFuture = null;
  }

  /// 校验当前登录账号与智云缓存账号是否一致，若账号发生变化则自动触发重置
  static Future<void> ensureAccountScope(String? currentUsername) async {
    if (currentUsername == null || currentUsername.isEmpty) return;
    final cachedAccount = _getCachedAccount();
    if (cachedAccount != null &&
        cachedAccount.isNotEmpty &&
        cachedAccount.toLowerCase() != currentUsername.toLowerCase()) {
      debugPrint(
        '[ZhiyunService] 检测到当前账号 ($currentUsername) 与智云缓存账号 ($cachedAccount) 不一致，正在执行数据重置隔离...',
      );
      await clearCache();
    }
  }

  /// 注册/更新课程的 Zhiyun course_id 映射
  static void registerCourseMapping(String courseName, String courseId) {
    final cleaned = cleanCourseName(courseName);
    final core = extractCoreCourseName(courseName);
    _userCourseIds[cleaned] = courseId;
    _userCourseIds[courseName] = courseId;
    if (core.isNotEmpty) _userCourseIds[core] = courseId;
    final box = _getHiveBox();
    box?.put('zhiyun_cid_$cleaned', courseId);
    box?.put('zhiyun_cid_$courseName', courseId);
    if (core.isNotEmpty) box?.put('zhiyun_cid_$core', courseId);
  }

  /// 注册/更新课节的 Zhiyun sub_id 映射
  static void registerSubIdMapping(
    String courseId,
    String dateStr,
    String subId, {
    int? hour,
    int? minute,
  }) {
    _knownSubIds['${courseId}_$dateStr'] = subId;
    if (hour != null) {
      _knownSubIds['${courseId}_${dateStr}_$hour'] = subId;
      if (minute != null) {
        _knownSubIds['${courseId}_${dateStr}_${hour}_$minute'] = subId;
      }
    }
  }

  /// 智能检测课程或特定课节当前是否正在智云课堂直播
  static bool checkIsLive({
    Map<String, dynamic>? item,
    DateTime? targetDate,
    Period? period,
  }) {
    final now = DateTime.now();

    // 0. 时间合理性硬防线：防止历史缓存/普通课节(如 status='1')被误判成“正在直播”
    if (period != null) {
      if (now.isBefore(
            period.startTime.subtract(const Duration(minutes: 20)),
          ) ||
          now.isAfter(period.endTime.add(const Duration(minutes: 25)))) {
        return false;
      }
    }

    final sDt = parseZhiyunTimestamp(_rawStartAt(item));
    final eDt = parseZhiyunTimestamp(_rawEndAt(item));
    if (eDt != null && now.isAfter(eDt.add(const Duration(minutes: 30)))) {
      return false;
    }
    if (sDt != null &&
        now.isBefore(sDt.subtract(const Duration(minutes: 20)))) {
      return false;
    }
    if (sDt != null &&
        eDt == null &&
        now.isAfter(sDt.add(const Duration(hours: 3)))) {
      return false;
    }
    if (period == null && sDt == null && targetDate != null) {
      // 目标日期若与今天不是同一天，绝不可能是直播
      if (targetDate.year != now.year ||
          targetDate.month != now.month ||
          targetDate.day != now.day) {
        return false;
      }
    }

    // 1. 排除明确已结束/未开始/仅回放状态
    final statusLabel = item?['status_label']?.toString() ?? '';
    final status = item?['status']?.toString() ?? '';
    final subStatus = item?['sub_status']?.toString() ?? '';
    final liveStatus = item?['live_status']?.toString() ?? '';
    if (status == '3' ||
        status == '4' ||
        status == '5' ||
        status == '6' ||
        subStatus == '3' ||
        subStatus == '5' ||
        subStatus == '6' ||
        liveStatus == '3' ||
        liveStatus == '4' ||
        liveStatus == '6' ||
        statusLabel.contains('回放') ||
        statusLabel.contains('录播') ||
        statusLabel.contains('已结束') ||
        statusLabel == '未开始') {
      return false;
    }

    // 2. 服务端明确的实时直播信号（注意：智云目录 status=='1' 为普通发布态，而 sub_status/live_status=='1'/'2'/'ing' 表示直播中）
    if (item != null) {
      if (subStatus == '1' ||
          subStatus == '2' ||
          liveStatus == '1' ||
          liveStatus == '2' ||
          liveStatus.toLowerCase() == 'ing') {
        return true;
      }
      if (statusLabel == '直播' ||
          statusLabel.contains('直播') ||
          statusLabel.toLowerCase() == 'live') {
        return true;
      }
      final isLiveField = item['is_live'];
      if (isLiveField == true ||
          isLiveField == 1 ||
          isLiveField == '1' ||
          isLiveField == 'true') {
        return true;
      }
      if (status == '2') {
        return true;
      }
      final liveType = item['live_type']?.toString();
      if (liveType == 'live') {
        return true;
      }
    }

    // 3. 仅当接口明确返回直播流地址（且尚未转为回放）时才判定为直播，
    // 禁止仅凭课表时间段“偷懒猜直播”（并非每门课/每节课都开启智云直播）。
    final hasReplayMedia =
        item != null &&
        ((item['playback'] != null &&
                item['playback'] != false &&
                item['playback'] != 'false' &&
                item['playback'].toString().isNotEmpty) ||
            ((item['video_url'] ??
                        item['play_url'] ??
                        item['m3u8'] ??
                        item['replay_url'])
                    ?.toString()
                    .trim()
                    .isNotEmpty ==
                true));
    if (hasReplayMedia || item == null) {
      return false;
    }

    bool hasActualLiveStream(dynamic val, [int depth = 0]) {
      if (val == null || depth > 4) return false;
      if (val is String) {
        final s = val.trim().toLowerCase();
        if (s.isEmpty ||
            s == '{}' ||
            s == '[]' ||
            s == 'null' ||
            s == 'false') {
          return false;
        }
        if (s.contains('livepgcabroad') || s.contains('_lhd.m3u8')) {
          return false;
        }
        return s.startsWith('http://') ||
            s.startsWith('https://') ||
            s.startsWith('webrtc://') ||
            s.startsWith('rtmp://') ||
            s.contains('.m3u8') ||
            s.contains('.flv');
      }
      if (val is Map) {
        for (final entry in val.entries) {
          if (entry.key.toString() == 'output_tts') continue;
          if (hasActualLiveStream(entry.value, depth + 1)) return true;
        }
        return false;
      }
      if (val is Iterable) {
        for (final el in val) {
          if (hasActualLiveStream(el, depth + 1)) return true;
        }
        return false;
      }
      return false;
    }

    final hasLiveMedia =
        hasActualLiveStream(item['live_url']) ||
        hasActualLiveStream(item['stream_url']) ||
        hasActualLiveStream(item['hls_url']) ||
        hasActualLiveStream(item['stream_m3u8']) ||
        hasActualLiveStream(item['stream_play']);
    if (hasLiveMedia) {
      if (period != null) {
        return now.isAfter(
              period.startTime.subtract(const Duration(minutes: 15)),
            ) &&
            now.isBefore(period.endTime.add(const Duration(minutes: 30)));
      }
      if (sDt != null) {
        final effectiveEnd = eDt ?? sDt.add(const Duration(minutes: 120));
        return now.isAfter(sDt.subtract(const Duration(minutes: 15))) &&
            now.isBefore(effectiveEnd.add(const Duration(minutes: 30)));
      }
      if (targetDate != null) {
        return targetDate.year == now.year &&
            targetDate.month == now.month &&
            targetDate.day == now.day;
      }
    }

    return false;
  }

  /// 递归检查字段中是否包含非空的回放/点播媒体内容（过滤空串、false、空 Map/List）
  static bool _hasNonEmptyReplayMedia(dynamic val, [int depth = 0]) {
    if (val == null || depth > 4) return false;
    if (val is bool) return val;
    if (val is String) {
      final s = val.trim();
      final lower = s.toLowerCase();
      if (s.isEmpty ||
          lower == 'false' ||
          lower == 'null' ||
          lower == '0' ||
          lower == '{}' ||
          lower == '[]') {
        return false;
      }
      if ((s.startsWith('{') && s.endsWith('}')) ||
          (s.startsWith('[') && s.endsWith(']'))) {
        try {
          return _hasNonEmptyReplayMedia(jsonDecode(s), depth + 1);
        } catch (_) {}
      }
      return true;
    }
    if (val is List) {
      for (final el in val) {
        if (_hasNonEmptyReplayMedia(el, depth + 1)) return true;
      }
      return false;
    }
    if (val is Map) {
      for (final entry in val.entries) {
        final k = entry.key.toString().toLowerCase();
        if (k == 'is_m3u8' ||
            k == 'is_mpc' ||
            k == 'thumb' ||
            k == 'thumbnail' ||
            k == 'pic' ||
            k == 'cover') {
          continue;
        }
        if (_hasNonEmptyReplayMedia(entry.value, depth + 1)) return true;
      }
      return false;
    }
    return false;
  }

  /// 智能检测课程或特定课节是否已在智云课堂生成录播回放
  static bool checkHasReplay({
    Map<String, dynamic>? item,
    DateTime? targetDate,
    Period? period,
  }) {
    if (item == null) return false;

    // 0. 显式下架/隐藏的课节视为无回放
    if (item['show']?.toString().trim().toLowerCase() == 'no') {
      return false;
    }

    // 1. 检查 item 中的明确回放/录播标记
    final statusLabel = item['status_label']?.toString() ?? '';
    if (statusLabel == '回放' ||
        statusLabel.contains('回放') ||
        statusLabel.contains('录播')) {
      return true;
    }
    final status = item['status']?.toString();
    final subStatus = item['sub_status']?.toString();
    if (status == '4' || status == '3' || status == '6' || subStatus == '6') {
      return true;
    }
    // 智云前端对独立上传的点播课节 type='video' 直接显示“播放”
    if (item['type']?.toString().trim().toLowerCase() == 'video') {
      return true;
    }
    if (_hasNonEmptyReplayMedia(item['playback']) ||
        _hasNonEmptyReplayMedia(item['save_playback']) ||
        _hasNonEmptyReplayMedia(item['playurl']) ||
        _hasNonEmptyReplayMedia(item['video_list'])) {
      return true;
    }
    final videoUrl =
        item['video_url'] ??
        item['play_url'] ??
        item['m3u8'] ??
        item['replay_url'];
    if (videoUrl != null && videoUrl.toString().trim().isNotEmpty) {
      return true;
    }
    final explicitReplay = item['has_replay'] ?? item['is_replay'];
    if (explicitReplay == true || explicitReplay?.toString() == '1') {
      return true;
    }

    // 检查嵌套在 content / sub_content 中的 save_playback / playback / relation_data
    for (final contentKey in const ['sub_content', 'content']) {
      final rawContent = item[contentKey];
      Map? contentMap;
      if (rawContent is Map) {
        contentMap = rawContent;
      } else if (rawContent is String && rawContent.trim().startsWith('{')) {
        try {
          final parsed = jsonDecode(rawContent);
          if (parsed is Map) contentMap = parsed;
        } catch (_) {}
      }
      if (contentMap != null) {
        if (_hasNonEmptyReplayMedia(contentMap['save_playback']) ||
            _hasNonEmptyReplayMedia(contentMap['playback']) ||
            _hasNonEmptyReplayMedia(contentMap['playurl']) ||
            _hasNonEmptyReplayMedia(contentMap['video_list'])) {
          return true;
        }
        final rel = contentMap['relation_data'];
        if (rel is Map &&
            ((rel['path']?.toString().trim().isNotEmpty ?? false) ||
                (rel['url']?.toString().trim().isNotEmpty ?? false))) {
          return true;
        }
      }
    }

    // 2. 时间维度：如果是未来的课节，绝无回放
    final now = DateTime.now();
    final lessonDate = targetDate ?? parseZhiyunTimestamp(_rawStartAt(item));
    if (lessonDate != null && lessonDate.isAfter(now)) {
      return false;
    }

    // 3. 若未给出任何回放标识/媒体链接，不凭“开课超过 30 分钟”假设有回放：
    // 同一门课的不同课节不一定都有回放，需由目录字段或流媒体探测实际证实。
    return false;
  }

  /// 从课程目录中筛选可能已经生成字幕/切片课件的候选课节：
  /// 1. 严格排除尚未开课的未来课节（start_at > now）；
  /// 2. 严格排除明确未录制/未开始的课节（无回放标记且非正在直播）；
  /// 3. 按 sub_id 去重（优先保留含回放标记的条目）并按开课时间正序排列。
  static List<Map<String, dynamic>> filterGeneratedResourceCandidates(
    List<Map<String, dynamic>> rawCat, {
    DateTime? now,
  }) {
    final refNow = now ?? DateTime.now();
    final deduped = <String, Map<String, dynamic>>{};
    final order = <String>[];

    for (final raw in rawCat) {
      final sid = (raw['sub_id']?.toString() ?? raw['id']?.toString() ?? '')
          .trim();
      if (sid.isEmpty) continue;
      final existing = deduped[sid];
      if (existing == null) {
        deduped[sid] = raw;
        order.add(sid);
      } else if (!checkHasReplay(item: existing) && checkHasReplay(item: raw)) {
        deduped[sid] = raw;
      }
    }

    final uniqueItems = [for (final sid in order) deduped[sid]!];
    final hasAnyReplaySignal = uniqueItems.any(
      (item) => checkHasReplay(item: item),
    );

    bool isExplicitlyUnrecorded(Map<String, dynamic> item) {
      final status = item['status']?.toString().trim() ?? '';
      final subStatus = item['sub_status']?.toString().trim() ?? '';
      final statusLabel = item['status_label']?.toString().trim() ?? '';
      if (status == '1' || subStatus == '1') return true;
      if (statusLabel.contains('未开始') ||
          statusLabel.contains('未开播') ||
          statusLabel.contains('预告')) {
        return true;
      }
      return false;
    }

    final candidates = <Map<String, dynamic>>[];
    for (final item in uniqueItems) {
      final startDt = parseZhiyunTimestamp(_rawStartAt(item));
      // 尚未开课的未来课节绝不可能已生成语音字幕或切片课件
      if (startDt != null && startDt.isAfter(refNow)) {
        continue;
      }

      final hasReplay = checkHasReplay(item: item, targetDate: startDt);
      final isLive = checkIsLive(item: item, targetDate: startDt);

      if (hasReplay || isLive) {
        candidates.add(item);
        continue;
      }

      // 仅当整个目录均缺乏回放状态字段（老接口降级）且该课节已过开课时间、
      // 未被显式标为“未开始/未录制”时，才交给二级资源接口探测兜底
      if (!hasAnyReplaySignal &&
          startDt != null &&
          !isExplicitlyUnrecorded(item)) {
        candidates.add(item);
      }
    }

    candidates.sort((a, b) {
      final da = parseZhiyunTimestamp(_rawStartAt(a));
      final db = parseZhiyunTimestamp(_rawStartAt(b));
      if (da == null && db == null) return 0;
      if (da == null) return 1;
      if (db == null) return -1;
      return da.compareTo(db);
    });

    return candidates;
  }

  /// 从课程目录项中提取时间
  static DateTime? _extractCatalogueItemDateTime(
    Map<String, dynamic> item,
    DateTime fallbackDate,
  ) {
    final parsed = parseZhiyunTimestamp(_rawStartAt(item));
    if (parsed != null) {
      return parsed;
    }
    final dateVal = item['date']?.toString();
    if (dateVal != null && dateVal.isNotEmpty) {
      final p = DateTime.tryParse(dateVal);
      if (p != null && (p.hour != 0 || p.minute != 0)) {
        return p;
      }
    }
    final title = _combinedCatalogueItemTitles(item);
    final timeMatch = RegExp(r'(\d{1,2}):(\d{2})').firstMatch(title);
    if (timeMatch != null) {
      final h = int.parse(timeMatch.group(1)!);
      final m = int.parse(timeMatch.group(2)!);
      return DateTime(
        fallbackDate.year,
        fallbackDate.month,
        fallbackDate.day,
        h,
        m,
      );
    }
    final secClock = _extractZjuSectionStartClock(title);
    if (secClock != null) {
      return DateTime(
        fallbackDate.year,
        fallbackDate.month,
        fallbackDate.day,
        secClock.hour,
        secClock.minute,
      );
    }
    return null;
  }

  /// 从智云课程目录中精准匹配目标日期及节次的单堂课记录
  ///
  /// 当一门课在同一天有多堂（如上午一堂、下午一堂）时：
  /// 1. 优先在正在上课的时间窗口内校准正在直播中的节次；
  /// 2. 优先通过上课时间（Period.startTime 与 item.start_at）的最小时间差精确匹配；
  /// 3. 辅助结合节次安排（如第1-2节 vs 第6-7节）；
  /// 4. 若时间信息缺失，结合课程当天排课次序与智云课表先后顺序对齐。
  static Map<String, dynamic>? findBestMatchingCatalogueItem({
    required List<Map<String, dynamic>> catalogue,
    required DateTime targetDate,
    Course? course,
    Period? period,
  }) {
    if (catalogue.isEmpty) return null;

    final dateKey =
        '${targetDate.year}-${targetDate.month.toString().padLeft(2, '0')}-${targetDate.day.toString().padLeft(2, '0')}';
    final shortDateKey = '${targetDate.month}月${targetDate.day}日';

    // 1. 筛选出属于目标日期的所有候选课节
    final sameDateItems = <Map<String, dynamic>>[];
    for (final item in catalogue) {
      final itemDate = _extractLessonDateFromItem(item);
      final title = _combinedCatalogueItemTitles(item);

      final isSameDay =
          itemDate != null &&
          itemDate.year == targetDate.year &&
          itemDate.month == targetDate.month &&
          itemDate.day == targetDate.day;

      final containsDate =
          title.contains(dateKey) || title.contains(shortDateKey);

      if (isSameDay || containsDate) {
        sameDateItems.add(item);
      }
    }

    if (sameDateItems.isEmpty) return null;
    if (sameDateItems.length == 1) return sameDateItems.first;

    // 当同一天存在多节课时，按多维度智能判定最优匹配：
    final now = DateTime.now();

    // 策略 A（实时直播优先）：若当前正处于该节课的上课时间窗口内，优先匹配正在直播状态的节次
    if (period != null) {
      final isCurrentPeriodActive =
          now.isAfter(period.startTime.subtract(const Duration(minutes: 15))) &&
          now.isBefore(period.endTime.add(const Duration(minutes: 15)));
      if (isCurrentPeriodActive) {
        for (final item in sameDateItems) {
          if (checkIsLive(item: item, period: period)) {
            return item;
          }
        }
      }
    }

    // 策略 B（绝对时间距离最接近匹配）：对比 Period.startTime 与 item.start_at / 标题中时间
    if (period != null) {
      Map<String, dynamic>? closestItem;
      int minDiffMs = 1 << 62;

      for (final item in sameDateItems) {
        final itemStart = _extractCatalogueItemDateTime(item, targetDate);
        if (itemStart != null) {
          final dayItemTime = DateTime(
            targetDate.year,
            targetDate.month,
            targetDate.day,
            itemStart.hour,
            itemStart.minute,
          );
          final diff = (dayItemTime.difference(
            period.startTime,
          )).abs().inMilliseconds;
          if (diff < minDiffMs) {
            minDiffMs = diff;
            closestItem = item;
          }
        }
      }

      // 如果最接近的一项时间差在合理范围内（2小时内，通常同一天不同课节间隔至少2~3小时以上）
      if (closestItem != null && minDiffMs <= 2 * 3600 * 1000) {
        return closestItem;
      }
    }

    // 策略 C（节次序号匹配）：从 Period 的描述中提取节次数字与智云标题对比
    if (period != null) {
      final periodSectionMatch = RegExp(
        r'第?\s*(\d+)',
      ).firstMatch(period.description);
      if (periodSectionMatch != null) {
        final secNum = periodSectionMatch.group(1);
        if (secNum != null) {
          for (final item in sameDateItems) {
            final title = _combinedCatalogueItemTitles(item);
            if (title.contains('第$secNum') ||
                title.contains('第 $secNum') ||
                title.contains('$secNum节')) {
              return item;
            }
          }
        }
      }
    }

    // 策略 D（当天节次排序对齐）：
    // 若当天同一门课有多个 Period，按 startTime 排序，并与按时间排序后的智云 catalogue 对应
    if (period != null) {
      try {
        if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
          final scholar = Get.find<Rx<Scholar>>(tag: 'scholar').value;
          final todayPeriods =
              scholar.periods
                  .where(
                    (p) =>
                        p.type == PeriodType.classes &&
                        (p.fromUid == period.fromUid ||
                            p.summary == period.summary ||
                            (course != null &&
                                (p.fromUid == course.id ||
                                    p.summary == course.name))) &&
                        p.startTime.year == targetDate.year &&
                        p.startTime.month == targetDate.month &&
                        p.startTime.day == targetDate.day,
                  )
                  .toList()
                ..sort((a, b) => a.startTime.compareTo(b.startTime));

          final rank = todayPeriods.indexWhere(
            (p) => p.startTime.isAtSameMomentAs(period.startTime),
          );

          if (rank >= 0) {
            final sortedItems = List<Map<String, dynamic>>.from(sameDateItems);
            sortedItems.sort((a, b) {
              final aStart = int.tryParse(a['start_at']?.toString() ?? '') ?? 0;
              final bStart = int.tryParse(b['start_at']?.toString() ?? '') ?? 0;
              if (aStart != bStart) return aStart.compareTo(bStart);
              final aId =
                  int.tryParse(
                    a['sub_id']?.toString() ?? a['id']?.toString() ?? '',
                  ) ??
                  0;
              final bId =
                  int.tryParse(
                    b['sub_id']?.toString() ?? b['id']?.toString() ?? '',
                  ) ??
                  0;
              return aId.compareTo(bId);
            });

            if (rank < sortedItems.length) {
              return sortedItems[rank];
            }
          }
        }
      } catch (_) {}
    }

    // 兜底返回第一个候选
    return sameDateItems.first;
  }

  /// 按智云课堂真实流媒体结果核验单节课是否确有直播或录播回放，避免仅靠排课时间段误判
  static Future<ZhiyunReplayInfo> _resolveVerifiedLessonReplayInfo({
    required String courseId,
    required String subId,
    required String courseName,
    required Map<String, dynamic>? matchedItem,
    required String shortDateKey,
    DateTime? targetDate,
    Period? period,
  }) async {
    final liveCachedItem = _liveSubItemCache['${courseId}_$subId'];
    final effectiveItem = <String, dynamic>{
      if (matchedItem != null) ...matchedItem,
      if (liveCachedItem != null) ...liveCachedItem,
    };
    final itemForCheck = effectiveItem.isEmpty ? matchedItem : effectiveItem;

    var isLive = checkIsLive(
      item: itemForCheck,
      targetDate: targetDate,
      period: period,
    );
    var hasReplay = checkHasReplay(
      item: itemForCheck,
      targetDate: targetDate,
      period: period,
    );

    final now = DateTime.now();
    final effectiveStart =
        period?.startTime ??
        (itemForCheck != null
            ? parseZhiyunTimestamp(_rawStartAt(itemForCheck))
            : null) ??
        targetDate;
    final effectiveEnd =
        period?.endTime ??
        (itemForCheck != null
            ? parseZhiyunTimestamp(_rawEndAt(itemForCheck))
            : null) ??
        effectiveStart?.add(const Duration(minutes: 120));

    final isFutureLesson =
        effectiveStart != null &&
        effectiveStart.isAfter(now.add(const Duration(minutes: 15)));
    final isInLiveWindow =
        effectiveStart == null ||
        (now.isAfter(effectiveStart.subtract(const Duration(minutes: 20))) &&
            now.isBefore(
              (effectiveEnd ?? effectiveStart.add(const Duration(minutes: 120)))
                  .add(const Duration(minutes: 30)),
            ));

    // 若目录/日程摘要未给出明确状态，主动探测该节真实音视频流
    if (!isLive && !hasReplay && !isFutureLesson) {
      final cacheKey = '${courseId}_$subId';
      final cached = _lessonAvailabilityCache[cacheKey];
      // 直播时间窗内若上次未探测到流，缓存缩短为 15 秒以便老师推流后立刻刷新可见
      final ttl =
          (isInLiveWindow &&
              cached != null &&
              !cached.isLive &&
              !cached.hasReplay)
          ? const Duration(seconds: 15)
          : const Duration(minutes: 2);
      if (cached != null && now.difference(cached.cachedAt) < ttl) {
        isLive = cached.isLive && isInLiveWindow;
        hasReplay = cached.hasReplay;
      } else {
        final streams = await fetchLessonStreams(
          courseId: courseId,
          subId: subId,
          preferLive: isInLiveWindow,
        ).timeout(const Duration(seconds: 6), onTimeout: () => const []);
        final refreshedLiveItem = _liveSubItemCache[cacheKey];
        if (streams.any((s) => !s.isLive) && !isInLiveWindow) {
          hasReplay = true;
          isLive = false;
        } else if ((streams.any((s) => s.isLive) ||
                (refreshedLiveItem != null &&
                    checkIsLive(
                      item: refreshedLiveItem,
                      targetDate: targetDate,
                      period: period,
                    ))) &&
            isInLiveWindow) {
          isLive = true;
        } else if (streams.any((s) => !s.isLive)) {
          hasReplay = true;
        }
        _lessonAvailabilityCache[cacheKey] = (
          isLive: isLive,
          hasReplay: hasReplay,
          cachedAt: now,
        );
      }
    }

    final rawSubTitle = itemForCheck?['sub_title']?.toString().trim();
    final rawPrimaryTitle = itemForCheck?['title']?.toString().trim();
    final rawTitle =
        (rawSubTitle != null &&
            rawSubTitle.isNotEmpty &&
            (rawPrimaryTitle == null ||
                rawPrimaryTitle.isEmpty ||
                matchesCourseName(courseName, rawPrimaryTitle)))
        ? rawSubTitle
        : (rawPrimaryTitle != null && rawPrimaryTitle.isNotEmpty
              ? rawPrimaryTitle
              : rawSubTitle);
    final lessonTitle = (rawTitle != null && rawTitle.isNotEmpty)
        ? rawTitle
        : (isLive
              ? '$shortDateKey 课堂直播'
              : hasReplay
              ? '$shortDateKey 课堂录播'
              : '$shortDateKey 智云课程');

    return ZhiyunReplayInfo(
      courseId: courseId,
      subId: subId,
      courseName: courseName,
      lessonTitle: lessonTitle,
      lessonDate: targetDate,
      hasReplay: hasReplay,
      isLive: isLive,
      isLessonSpecific: true,
      livingroomUrl: buildLivingroomUrl(courseId, subId),
    );
  }

  // 首页日课表的时间可能只在 list 的分组键上。不能把该键当成课程 ID，
  // 也不能把只有日期（零点）的月分组当成具体的上课时间。
  static List<Map<String, dynamic>> homeScheduleItems(dynamic response) {
    final result = <Map<String, dynamic>>[];
    void visit(dynamic node, [dynamic slot, dynamic end]) {
      if (node is List) {
        for (final child in node) {
          visit(child, slot, end);
        }
        return;
      }
      if (node is! Map) return;
      if (isCourseOffShelfMeta(node)) return;
      final children = node['course'] ?? node['courses'];
      if (children != null) {
        visit(children, _rawStartAt(node) ?? slot, _rawEndAt(node) ?? end);
        return;
      }
      if (node['course_id'] != null ||
          node['courseId'] != null ||
          node['id'] != null) {
        final cid = (node['course_id'] ?? node['courseId'] ?? node['id'])
            ?.toString()
            .trim();
        if (cid == null || cid.isEmpty || cid == '0' || cid == 'null') return;
        final row = _normalizeCatalogueItem(node, knownCourseId: cid);
        row['course_id'] = cid;
        row['course_title'] =
            node['course_title'] ?? node['course_name'] ?? node['title'] ?? '';
        final directTeacher =
            (node['teacher'] ??
                    node['realname'] ??
                    node['lecturer_name'] ??
                    node['teacher_name'] ??
                    '')
                .toString()
                .trim();
        if (directTeacher.isNotEmpty) {
          row['teacher'] = directTeacher;
        } else {
          final extractedTeachers = _extractTeacherTokens(node['teachers']);
          row['teacher'] = extractedTeachers.join(',');
        }
        final roomName = _extractItemRoom(node);
        if (roomName.isNotEmpty) {
          row['room_name'] = roomName;
        }
        final start =
            parseZhiyunTimestamp(_rawStartAt(row)) ??
            parseZhiyunTimestamp(slot)?.toLocal();
        final finish = parseZhiyunTimestamp(_rawEndAt(row) ?? end);
        if (start != null && (start.hour != 0 || start.minute != 0)) {
          row['start_at'] = start.millisecondsSinceEpoch;
        }
        if (finish != null) row['end_at'] = finish.millisecondsSinceEpoch;
        result.add(row);
        return;
      }
      for (final entry in node.entries) {
        final key = entry.key.toString();
        final isSlot = RegExp(r'^\d{10}(?:\d{3})?$').hasMatch(key);
        visit(entry.value, isSlot ? key : slot, end);
      }
    }

    if (response is Map) {
      final data = response['data'] ?? response['params'];
      visit(response['list'] ?? (data is Map ? data['list'] ?? data : data));
    } else {
      visit(response);
    }
    return result;
  }

  static int? _startDeltaInSlot(Map<String, dynamic> item, Period period) {
    final start = period.startTime;
    final duration = period.endTime.difference(start).inSeconds;
    if (duration <= 0 || period.type != PeriodType.classes) return null;
    final begin = _extractLessonDateFromItem(item)?.toLocal();
    if (begin == null ||
        !_sameDay(begin, start) ||
        (begin.hour == 0 && begin.minute == 0)) {
      return null;
    }
    final end = parseZhiyunTimestamp(_rawEndAt(item))?.toLocal();
    final delta = begin.difference(start).inSeconds.abs();
    if (end != null) {
      if (!end.isAfter(begin) ||
          !end.isAfter(start) ||
          !begin.isBefore(period.endTime)) {
        return null;
      }
      final overlap = (end.isBefore(period.endTime) ? end : period.endTime)
          .difference(begin.isAfter(start) ? begin : start)
          .inSeconds;
      // 智云可把教务的一次连堂拆成多条，或把两节合成一条。
      final length = end.difference(begin).inSeconds;
      if (length > 6 * 3600 ||
          overlap * 2 < (duration < length ? duration : length)) {
        return null;
      }
    } else if (delta > 15 * 60) {
      return null;
    }

    return delta;
  }

  static Set<String> _extractTeacherTokens(dynamic raw) {
    final result = <String>{};
    if (raw == null) return result;
    const placeholders = {
      '',
      '未知',
      '未知教师',
      '未定',
      '待定',
      '暂无',
      'null',
      '--',
    };
    void collect(dynamic node) {
      if (node == null) return;
      if (node is List) {
        for (final el in node) {
          collect(el);
        }
        return;
      }
      if (node is Map) {
        collect(
          node['realname'] ??
              node['name'] ??
              node['teacher_name'] ??
              node['lecturer_name'] ??
              node['teacher'],
        );
        return;
      }
      for (final part in node.toString().split(RegExp(r'[,，、;/|\s]+'))) {
        final trimmed = part.trim();
        if (!placeholders.contains(trimmed) && trimmed.length >= 2) {
          result.add(trimmed);
        }
      }
    }

    collect(raw);
    return result;
  }

  static Set<String> _extractItemTeacherTokens(Map<String, dynamic> item) {
    return {
      ..._extractTeacherTokens(item['teacher']),
      ..._extractTeacherTokens(item['realname']),
      ..._extractTeacherTokens(item['lecturer_name']),
      ..._extractTeacherTokens(item['teacher_name']),
      ..._extractTeacherTokens(item['teachers']),
    };
  }

  static String _extractItemRoom(Map node) {
    for (final key in const [
      'room_name',
      'room',
      'classroom',
      'SKJSM',
      'skjsm',
      'location',
      'place',
      'address',
    ]) {
      final raw = node[key]?.toString().trim() ?? '';
      if (raw.isNotEmpty && raw != 'null' && raw != '未知') {
        return raw;
      }
    }
    return '';
  }

  static String _normalizeRoomToken(String raw, {bool stripCampus = false}) {
    var s = raw.trim().toLowerCase();
    if (s.isEmpty || s == '未知' || s == '未定' || s == '待定' || s == 'null') {
      return '';
    }
    s = s.replaceAll(RegExp(r'[\(（][^)）]*[\)）]'), '');
    if (stripCampus) {
      s = s.replaceFirst(
        RegExp(r'^(紫金港|玉泉|西溪|华家池|之江|舟山|海宁|海宁国际)(校区)?'),
        '',
      );
    }
    s = s.replaceAll(RegExp(r'[\s\-_·—/\\.,，。:：]+'), '');
    return s;
  }

  static bool _roomsMatch(String a, String b) {
    final fullA = _normalizeRoomToken(a);
    final fullB = _normalizeRoomToken(b);
    if (fullA.isEmpty || fullB.isEmpty) return false;
    if (fullA == fullB) return true;
    final coreA = _normalizeRoomToken(a, stripCampus: true);
    final coreB = _normalizeRoomToken(b, stripCampus: true);
    if (coreA.isNotEmpty && coreB.isNotEmpty && coreA == coreB) return true;
    for (final pair in [
      (fullA, fullB),
      (coreA, coreB),
    ]) {
      final x = pair.$1;
      final y = pair.$2;
      if (x.length >= 3 && y.length >= 3 && (x.contains(y) || y.contains(x))) {
        return true;
      }
    }
    return false;
  }

  /// 先限定同日、同时间段，课名、教师与教室用于消歧。不同课程并列时绝不猜测；
  /// 若并列项均指向同一门课程 (`course_id` 唯一) 但拆分了多个平行教室 `sub_id`，
  /// 则在无法靠教室/教师唯一区分时返回课程级匹配，避免误报“未匹配到课节”。
  static Map<String, dynamic>? matchHomeSession({
    required Course course,
    required Period period,
    required Iterable<Map<String, dynamic>> sessions,
  }) {
    final teachers = <String>{
      ..._extractTeacherTokens(course.teacher),
      for (final s in course.sessions) ..._extractTeacherTokens(s.teacher),
    };
    final periodLocation = period.location.trim();
    final roomHints = <String>{
      if (periodLocation.isNotEmpty && periodLocation != '未知')
        periodLocation
      else
        for (final s in course.sessions)
          if (s.location != null &&
              s.location!.trim().isNotEmpty &&
              s.location!.trim() != '未知')
            s.location!.trim(),
    };
    final bestItems = <Map<String, dynamic>>[];
    int? bestScore;
    for (final item in sessions) {
      final cid = item['course_id']?.toString().trim() ?? '';
      if (cid.isEmpty || cid == '0' || isCourseOffShelfMeta(item)) continue;
      final delta = _startDeltaInSlot(item, period);
      if (delta == null) continue;

      final title = (item['course_title'] ?? item['title'] ?? '').toString();
      final itemTeachers = _extractItemTeacherTokens(item);
      final itemRoom = _extractItemRoom(item);
      final sameName =
          title.isNotEmpty && matchesCourseName(course.name, title);
      final sameTeacher =
          itemTeachers.isNotEmpty &&
          teachers.any(
            (t) => itemTeachers.any((it) => it == t || it.contains(t) || t.contains(it)),
          );
      final sameRoom =
          itemRoom.isNotEmpty &&
          roomHints.any((r) => _roomsMatch(r, itemRoom));
      // 同一节课允许几分钟的开播偏移；别让同名的下一节压过准时开始的课。
      final score =
          (delta <= 15 * 60 ? 8 : 0) +
          (sameName ? 4 : 0) +
          (sameTeacher ? 2 : 0) +
          (sameRoom ? 1 : 0);
      if (bestScore == null || score > bestScore) {
        bestItems
          ..clear()
          ..add(item);
        bestScore = score;
      } else if (score == bestScore) {
        bestItems.add(item);
      }
    }
    if (bestItems.isEmpty) return null;

    final uniqueCourseIds = bestItems
        .map((e) => e['course_id']?.toString().trim() ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();
    if (uniqueCourseIds.length > 1) {
      _logZhiyun('homeMatch', '同一时段存在多个无法区分的课节');
      return null;
    }

    final uniqueSubIds = bestItems
        .map((e) => e['sub_id']?.toString().trim() ?? '')
        .where((sid) => sid.isNotEmpty && sid != uniqueCourseIds.first)
        .toSet();
    if (uniqueSubIds.length <= 1) {
      return bestItems.first;
    }

    // 所有最高分候选同属一门课程（如大班平行研讨室），但无法靠教室/教师唯一确定 sub_id：
    // 返回课程级映射（移除 sub_id 防止误跳他人教室），由课程房间展示完整课节目录。
    _logZhiyun(
      'homeMatch',
      '同课程(${uniqueCourseIds.first})同一时段存在 ${uniqueSubIds.length} 个平行教室课节，按课程级房间匹配',
    );
    return Map<String, dynamic>.from(bestItems.first)
      ..remove('sub_id')
      ..remove('subId')
      ..remove('course_subject')
      ..remove('course_sub_id')
      ..remove('final_sub_setting');
  }

  static List<Period> coursePeriods(
    Course course, {
    String? semesterName,
    String? preferredHalfTag,
  }) {
    if (!Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) return [];
    final scholar = Get.find<Rx<Scholar>>(tag: 'scholar').value;
    final periods = <Period>[];
    final half = _normalizeHalfTag(preferredHalfTag);
    final courseId = course.id?.trim();
    for (final sem in scholar.semesters) {
      final matchesSemester = semesterName != null
          ? sem.name == semesterName
          : (sem.courses.values.contains(course) ||
                (courseId != null &&
                    courseId.isNotEmpty &&
                    sem.courses.values.any((c) => c.id == courseId)));
      if (!matchesSemester) {
        continue;
      }
      for (final p in sem.periods) {
        final matchesCourse =
            p.summary.trim() == course.name.trim() ||
            (courseId != null &&
                courseId.isNotEmpty &&
                p.fromUid == courseId);
        if (p.type != PeriodType.classes || !matchesCourse) {
          continue;
        }
        if (half != null &&
            sem.isFirstHalfDate(p.startTime) !=
                (half == 'autumn' || half == 'spring')) {
          continue;
        }
        periods.add(p);
      }
    }
    return periods..sort((a, b) => b.startTime.compareTo(a.startTime));
  }

  static bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  /// 构建 `get-my-course-day` 查询地址：实测智云仅识别 `day=` 参数，传入 `date=` 会被服务端忽略并误返回当天课表。
  @visibleForTesting
  static List<Uri> buildHomeDayUris(DateTime day) => _dayUris(day);

  static List<Uri> _dayUris(DateTime day) {
    final local = day.toLocal();
    final key =
        '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}';
    final short = '${local.year}-${local.month}-${local.day}';
    Uri uri(String base, String query) => Uri.parse(
      '$base/courseapi/v2/course-live/get-my-course-day?$query&tenant_code=$_kTenantCode',
    );
    return [
      uri(_kZhiyunApiBaseUrl, 'day=$key'),
      if (key != short) uri(_kZhiyunApiBaseUrl, 'day=$short'),
      uri(_kZhiyunBaseUrl, 'day=$key'),
    ];
  }

  static Future<List<Map<String, dynamic>>?> _loadHomeDay(DateTime date) async {
    final localDate = date.toLocal();
    final client = createHttpClient(timeout: const Duration(seconds: 8));
    try {
      var token = getCachedZhiyunToken() ?? await ensureValidToken();
      var refreshed = false;
      final uris = _dayUris(localDate);
      for (var i = 0; i < uris.length; i++) {
        final uri = uris[i];
        if (token == null || token.isEmpty) break;
        try {
          Future<HttpClientResponse> request() async {
            final req = await client.getUrl(uri);
            req.followRedirects = false;
            _applyZhiyunApiHeaders(req, token);
            return req.close();
          }

          final resp = await request().timeout(const Duration(seconds: 8));
          _syncServerClockFromResponse(resp);
          final body = await resp
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(seconds: 8));
          if (_isAuthErrorResponse(resp.statusCode, body)) {
            if (refreshed) break;
            refreshed = true;
            token = await ensureValidToken(forceRefresh: true);
            i--; // 新凭据先重试同一日期格式。
            continue;
          }
          if (resp.statusCode != 200) continue;
          final decoded = jsonDecode(body);
          final items = homeScheduleItems(decoded);
          final sameDayItems = items.where((row) {
            final dt = _extractLessonDateFromItem(row)?.toLocal();
            return dt != null && _sameDay(dt, localDate);
          }).toList();
          if (sameDayItems.isNotEmpty) {
            return sameDayItems;
          }
          if (decoded is Map && decoded['code']?.toString() == '0') {
            final topList = decoded['list'];
            final dataList = decoded['data'] is Map
                ? (decoded['data'] as Map)['list']
                : null;
            final listNode = topList ?? dataList;
            if ((listNode is List || listNode is Map) &&
                listNode.isEmpty == true) {
              return [];
            }
          }
        } catch (_) {
          continue;
        }
      }
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 仅使用个人主页的实际排课。旧的自动 ID、全站同名搜索及预制课列表
  /// 都不参与决策；course_id/sub_id 是排课命中后才取用的跳转参数。
  static Future<Map<String, dynamic>?> resolveHomeSession({
    required Course course,
    Period? period,
    DateTime? lessonDate,
    String? semesterName,
    String? preferredHalfTag,
    Future<List<Map<String, dynamic>>?> Function(DateTime)? loadDay,
  }) async {
    if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
      await ensureAccountScope(
        Get.find<Rx<Scholar>>(tag: 'scholar').value.username,
      );
    }
    _ensureCacheSchemaUpgraded();
    if (isExplicitlyUnbound(course.name, courseCode: course.id)) return null;
    final manual = _manualCourseId(
      course.name,
      courseCode: course.id,
      hint: inferSemesterHint(
        course: course,
        semesterName: semesterName,
        preferredHalfTag: preferredHalfTag,
        targetDate: period?.startTime ?? lessonDate,
      ),
    );
    if (manual != null) return {'course_id': manual};
    final cutoff = DateTime.now().add(const Duration(minutes: 20));
    final isFuturePeriod = period != null && period.startTime.isAfter(cutoff);
    // 若用户点击的是已开课课程的未来节次（如日程/接下来的明后天课程），
    // 不直接判“未匹配”，而是用该课程过往已上节次定位课程级 course_id（不绑定旧 sub_id）。
    final periods = (period != null && !isFuturePeriod)
        ? [period]
        : coursePeriods(
                course,
                semesterName: semesterName,
                preferredHalfTag: preferredHalfTag,
              )
              .where(
                (p) =>
                    !p.startTime.isAfter(cutoff) &&
                    (isFuturePeriod ||
                        lessonDate == null ||
                        _sameDay(p.startTime, lessonDate)),
              )
              .toList();
    if (periods.isEmpty) {
      _logZhiyun('homeMatch', '所选学期无已开始的本地课次');
      return null;
    }

    Map<String, dynamic> finalizeMatch(Map<String, dynamic> match) {
      if (!isFuturePeriod) return match;
      return Map<String, dynamic>.from(match)
        ..remove('sub_id')
        ..remove('subId')
        ..remove('course_subject')
        ..remove('course_sub_id')
        ..remove('final_sub_setting');
    }

    final fetcher = loadDay ?? _loadHomeDay;
    Future<List<Map<String, dynamic>>?> fetchDaySafe(DateTime date) async {
      try {
        return await fetcher(date).timeout(const Duration(seconds: 20));
      } on TimeoutException {
        _logZhiyun('homeMatch', '主页日课表超时，尝试已同步排课');
        return null;
      } on IOException catch (error) {
        _logZhiyun('homeMatch', '主页日课表请求失败：${error.runtimeType}');
        return null;
      }
    }

    final target = periods.first;
    // null 表示请求失败，空列表表示主页确认当天没有排课。
    final firstDayRows = await fetchDaySafe(target.startTime);
    final probedDays = <String, List<Map<String, dynamic>>?>{
      '${target.startTime.year}-${target.startTime.month}-${target.startTime.day}':
          firstDayRows,
    };

    List<Map<String, dynamic>>? cached;
    for (final p in periods) {
      final sameDay = _sameDay(p.startTime, target.startTime);
      final rows = sameDay && firstDayRows != null
          ? firstDayRows
          : (cached ??= getMySyncedSessions());
      final match = matchHomeSession(course: course, period: p, sessions: rows);
      if (match != null) {
        _logZhiyun(
          'homeMatch',
          '按上课时间命中${sameDay && firstDayRows != null ? "主页日课表" : "同步排课"}，候选记录 ${rows.length} 条',
        );
        return finalizeMatch(match);
      }
    }

    // 课程级入口（或未来节次降级）若最近一次课碰上停课/调休/未录课，最多再向前探测 2 个不同上课日。
    if ((period == null || isFuturePeriod) && firstDayRows != null) {
      var extraProbes = 0;
      for (final p in periods) {
        final dayKey = '${p.startTime.year}-${p.startTime.month}-${p.startTime.day}';
        if (probedDays.containsKey(dayKey)) continue;
        if (extraProbes >= 2) break;
        extraProbes++;
        final rows = await fetchDaySafe(p.startTime);
        probedDays[dayKey] = rows;
        if (rows == null || rows.isEmpty) continue;
        for (final candidatePeriod in periods.where(
          (cp) => _sameDay(cp.startTime, p.startTime),
        )) {
          final match = matchHomeSession(
            course: course,
            period: candidatePeriod,
            sessions: rows,
          );
          if (match != null) {
            _logZhiyun(
              'homeMatch',
              '按近期上课日命中主页日课表（探测第 ${extraProbes + 1} 天），候选记录 ${rows.length} 条',
            );
            return finalizeMatch(match);
          }
        }
      }
    }

    _logZhiyun(
      'homeMatch',
      '未找到唯一排课：本地课次 ${periods.length}，日课表 ${firstDayRows?.length ?? "不可用"}，同步排课 ${cached?.length ?? 0}',
    );
    return null;
  }

  /// 解析指定课程/节次的回放或直播信息。
  static Future<ZhiyunReplayInfo?> getLessonReplay({
    required Course course,
    Period? period,
    DateTime? lessonDate,
    String? semesterName,
    String? preferredHalfTag,
    Future<List<Map<String, dynamic>>?> Function(DateTime)? loadDay,
  }) async {
    // 1. 若为体育、身体素质、实践等非录播课程，坚决不展示回放入口（自动隐藏）
    if (!isRecordableCourse(course.name, courseCode: course.id)) {
      return null;
    }

    final row = await resolveHomeSession(
      course: course,
      period: period,
      lessonDate: lessonDate,
      semesterName: semesterName,
      preferredHalfTag: preferredHalfTag,
      loadDay: loadDay,
    );
    final courseId = row?['course_id']?.toString();
    if (courseId != null && courseId.isNotEmpty) {
      final target = period?.startTime ?? lessonDate;
      final now = DateTime.now();
      final liveWindow =
          period != null &&
          !now.isBefore(
            period.startTime.subtract(const Duration(minutes: 20)),
          ) &&
          !now.isAfter(period.endTime.add(const Duration(minutes: 30)));
      var subId = row?['sub_id']?.toString();
      if (subId == courseId || subId == '' || subId == '0') subId = null;
      // 日程本身足以直达课节，不等待全量课程同步或目录归档。
      if (target != null && subId != null) {
        return _resolveVerifiedLessonReplayInfo(
          courseId: courseId,
          subId: subId,
          courseName: course.name,
          matchedItem: row,
          shortDateKey: '${target.month}月${target.day}日',
          targetDate: target,
          period: period,
        );
      }
      if (subId != null && checkIsLive(item: row)) {
        return ZhiyunReplayInfo(
          courseId: courseId,
          subId: subId,
          courseName: course.name,
          lessonTitle: '${course.name} 课堂直播',
          isLive: true,
          hasReplay: false,
          isLessonSpecific: true,
          livingroomUrl: buildLivingroomUrl(courseId, subId),
        );
      }
      final catalogue = await fetchCourseCatalogue(
        courseId,
        forceRefresh: liveWindow,
      ).timeout(const Duration(seconds: 8), onTimeout: () => const []);
      final isFuturePeriod =
          period != null &&
          period.startTime.isAfter(now.add(const Duration(minutes: 20)));
      if (period != null && !isFuturePeriod) {
        // 只在已选定的课程内按同一时间窗补课节，不拿同日其他节次兜底。
        final lesson = matchHomeSession(
          course: course,
          period: period,
          sessions: catalogue.map((item) => {...item, 'course_id': courseId}),
        );
        final sid = lesson?['sub_id']?.toString();
        if (sid != null && sid.isNotEmpty && sid != courseId && sid != '0') {
          return _resolveVerifiedLessonReplayInfo(
            courseId: courseId,
            subId: sid,
            courseName: course.name,
            matchedItem: lesson,
            shortDateKey: '${period.startTime.month}月${period.startTime.day}日',
            targetDate: period.startTime,
            period: period,
          );
        }
      }
      final live = period == null
          ? catalogue.firstWhereOrNull((item) => checkIsLive(item: item))
          : null;
      final liveSubId = live?['sub_id']?.toString();
      return ZhiyunReplayInfo(
        courseId: courseId,
        subId: liveSubId,
        courseName: course.name,
        lessonTitle: '${course.name} 智云课程房间',
        lessonDate: target,
        hasReplay:
            catalogue.any((item) => checkHasReplay(item: item)) ||
            checkHasReplay(item: row),
        isLive: live != null || checkIsLive(item: row, period: period),
        isLessonSpecific: false,
        livingroomUrl: buildCourseLivingroomUrl(courseId, subId: liveSubId),
      );
    }

    final targetDate = period?.startTime ?? lessonDate;
    return ZhiyunReplayInfo(
      courseId: null,
      subId: null,
      courseName: course.name,
      lessonTitle: '${course.name} 智云课堂',
      lessonDate: targetDate,
      hasReplay: false,
      isLive: false,
      isLessonSpecific: false,
      livingroomUrl: buildSearchContentUrl(course.name),
    );
  }

  /// 按日期实时查询某门课当日/指定日期的课节 sub_id（用于正在直播但目录尚未归档的课节）
  static Future<String?> fetchActiveSubIdForDate(
    String courseId,
    DateTime targetDate, {
    Period? period,
    bool bypassCache = false,
  }) async {
    final dateKey =
        '${targetDate.year}-${targetDate.month.toString().padLeft(2, '0')}-${targetDate.day.toString().padLeft(2, '0')}';
    if (!bypassCache) {
      String? cached;
      if (period != null) {
        cached =
            _knownSubIds['${courseId}_${dateKey}_${period.startTime.hour}_${period.startTime.minute}'];
      } else {
        cached = _knownSubIds['${courseId}_$dateKey'];
      }
      if (cached != null && cached.isNotEmpty && cached != courseId) {
        return cached;
      }
    }

    final client = createHttpClient();
    try {
      var token = await ensureValidToken();
      final candidateItems = <Map<String, dynamic>>[];

      final uris = <Uri>[
        ..._dayUris(targetDate),
        Uri.parse(
          '$_kZhiyunApiBaseUrl/courseapi/v2/schedule/search-live-course-list?course_id=$courseId&show_all=1&show_delete=1&with_sub_duration=1&start_at_asc=1',
        ),
        Uri.parse(
          '$_kZhiyunApiBaseUrl/courseapi/v2/course-live/search-live-course-list?all=1&course_id=$courseId&need_time_quantum=1&unique_course=1&with_sub_duration=1&with_sub_data=1&with_room_data=1&show_all=1&show_delete=2',
        ),
        Uri.parse(
          '$_kZhiyunBaseUrl/courseapi/v2/course-live/search-live-course-list?all=1&course_id=$courseId&need_time_quantum=1&unique_course=1&with_sub_duration=1&with_sub_data=1&with_room_data=1&show_all=1&show_delete=2',
        ),
      ];

      Future<(int, String)> requestJson(Uri uri, String? tk) async {
        final req = await client.getUrl(uri);
        req.followRedirects = false;
        _applyZhiyunApiHeaders(req, tk);
        final resp = await req.close().timeout(const Duration(seconds: 6));
        _syncServerClockFromResponse(resp);
        final body = await resp.transform(utf8.decoder).join();
        return (resp.statusCode, body);
      }

      bool refreshedOnce = false;
      for (final uri in uris) {
        try {
          var (status, body) = await requestJson(uri, token);
          final trimmed = body.trimLeft();
          bool authExpired =
              status == 401 ||
              status == 403 ||
              status == 301 ||
              status == 302 ||
              trimmed.startsWith('<');
          dynamic decoded;
          if (!authExpired && status == 200 && trimmed.isNotEmpty) {
            try {
              decoded = jsonDecode(body);
              if (decoded is Map) {
                final cStr = decoded['code']?.toString() ?? '';
                final mStr = (decoded['msg'] ?? decoded['message'] ?? '')
                    .toString()
                    .toLowerCase();
                if (cStr == '401' ||
                    cStr == '403' ||
                    cStr == '-401' ||
                    mStr.contains('登录') ||
                    mStr.contains('认证') ||
                    mStr.contains('unauthorized')) {
                  authExpired = true;
                }
              }
            } catch (_) {}
          }
          if (authExpired && !refreshedOnce) {
            refreshedOnce = true;
            token = await ensureValidToken(forceRefresh: true);
            (status, body) = await requestJson(uri, token);
            if (status == 200 && !body.trimLeft().startsWith('<')) {
              try {
                decoded = jsonDecode(body);
              } catch (_) {
                decoded = null;
              }
            }
          }
          if (decoded == null) continue;
          final rows = uri.path.endsWith('/get-my-course-day')
              ? homeScheduleItems(decoded)
              : _extractSubItemsFromResponse(decoded);
          for (final item in rows) {
            if (period != null && _startDeltaInSlot(item, period) == null) {
              continue;
            }
            final itemCid = item['course_id']?.toString() ?? '';
            if (itemCid.isEmpty || itemCid == courseId) {
              final sid = item['sub_id']?.toString() ?? '';
              if (sid.isNotEmpty && sid != courseId) {
                _liveSubItemCache['${courseId}_$sid'] = item;
              }
              candidateItems.add(item);
            }
          }
          if (candidateItems.any((e) {
            final sid = e['sub_id']?.toString() ?? '';
            return sid.isNotEmpty && sid != courseId;
          })) {
            break;
          }
        } catch (_) {}
      }

      if (candidateItems.isNotEmpty) {
        _registerSubIdsFromList(courseId, candidateItems);
        final validCandidates = candidateItems.where((e) {
          final sid = e['sub_id']?.toString() ?? '';
          return sid.isNotEmpty && sid != courseId;
        }).toList();
        final matched = findBestMatchingCatalogueItem(
          catalogue: validCandidates,
          targetDate: targetDate,
          period: period,
        );
        final matchedSubId = matched?['sub_id']?.toString();
        if (matchedSubId != null &&
            matchedSubId.isNotEmpty &&
            matchedSubId != courseId) {
          return matchedSubId;
        }
        for (final item in validCandidates) {
          if (checkIsLive(item: item, targetDate: targetDate, period: period)) {
            final sid = item['sub_id']?.toString();
            if (sid != null && sid.isNotEmpty && sid != courseId) return sid;
          }
        }
        if (validCandidates.length == 1) {
          return validCandidates.first['sub_id']?.toString();
        }
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
    if (period != null) return null;
    final fallbackCached = _knownSubIds['${courseId}_$dateKey'];
    if (fallbackCached != null && fallbackCached != courseId) {
      return fallbackCached;
    }
    return null;
  }

  /// 通过统一身份认证登录智云课堂并动态同步“我的课程”所有课程及课节回放映射
  static Future<int> syncFromMyCourses({
    HttpClient? httpClient,
    Cookie? ssoCookie,
    String? username,
    String? password,
  }) async {
    final pending = _syncFuture;
    if (pending != null) {
      return await pending;
    }
    final future = _doSyncFromMyCourses(
      httpClient: httpClient,
      ssoCookie: ssoCookie,
      username: username,
      password: password,
    );
    _syncFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_syncFuture, future)) {
        _syncFuture = null;
      }
    }
  }

  static Future<int> _doSyncFromMyCourses({
    HttpClient? httpClient,
    Cookie? ssoCookie,
    String? username,
    String? password,
  }) async {
    // 始终使用专用的 DIRECT 直连客户端，绕过系统代理，防止校园网内网握手失败
    final client = createHttpClient();

    try {
      _ensureCacheSchemaUpgraded();
      final resolvedCreds = await _resolveZjuCredentials(
        username: username,
        password: password,
      );
      final u = resolvedCreds?.username ?? username?.trim();
      final p = resolvedCreds?.password ?? password;

      if (u != null && u.isNotEmpty) {
        await ensureAccountScope(u);
      }

      String? token;
      if (ssoCookie != null) {
        if (ssoCookie.value.trim().isNotEmpty) {
          _cachedSsoCookieValue = ssoCookie.value.trim();
          _cachedSsoCookieTime = DateTime.now();
        }
        token = await _loginZhiyunCas(client, ssoCookie);
      } else {
        token = await ensureValidToken();
        if ((token == null || token.isEmpty) &&
            u != null &&
            u.isNotEmpty &&
            p != null &&
            p.isNotEmpty) {
          final freshCookie = await ZjuAm.getSsoCookie(client, u, p);
          if (freshCookie != null) {
            final cleanVal = freshCookie.value.trim();
            if (cleanVal.isNotEmpty) {
              _cachedSsoCookieValue = cleanVal;
              _cachedSsoCookieTime = DateTime.now();
            }
            token = await _loginZhiyunCas(client, freshCookie);
          }
        }
      }
      token ??= getCachedZhiyunToken();
      if (token == null || token.isEmpty) {
        debugPrint('[ZhiyunService] 暂无有效智云 Token，跳过课程自动同步');
        _logZhiyun(
          'sync',
          (u == null || u.isEmpty || p == null || p.isEmpty)
              ? '跳过智云课程同步：缺少学号或密码凭据'
              : '跳过智云课程同步：未获取到有效智云 Token',
          level: CelechronLogLevel.warning,
        );
        return 0;
      }
      var authToken = token;
      var refreshedTokenOnce = false;
      Future<String?>? pendingRefresh;

      Future<String?> refreshSyncTokenOnce() async {
        if (refreshedTokenOnce) return authToken;
        if (pendingRefresh != null) return await pendingRefresh;
        refreshedTokenOnce = true;
        final f = () async {
          final refreshed = await ensureValidToken(forceRefresh: true);
          if (refreshed != null && refreshed.isNotEmpty) {
            authToken = refreshed;
          }
          return authToken;
        }();
        pendingRefresh = f;
        try {
          return await f;
        } finally {
          if (identical(pendingRefresh, f)) pendingRefresh = null;
        }
      }

      Future<Map<String, dynamic>?> fetchSyncJson(
        Uri uri, {
        bool allowRefresh = true,
      }) async {
        Future<(int, String)> doGet(String tk) async {
          final req = await client.getUrl(uri);
          req.followRedirects = false;
          _applyZhiyunApiHeaders(req, tk);
          final resp = await req.close().timeout(const Duration(seconds: 8));
          _syncServerClockFromResponse(resp);
          final body = await resp.transform(utf8.decoder).join();
          return (resp.statusCode, body);
        }

        var (status, body) = await doGet(authToken);
        if (allowRefresh &&
            _isAuthErrorResponse(status, body) &&
            !refreshedTokenOnce) {
          final updated = await refreshSyncTokenOnce();
          if (updated != null && updated.isNotEmpty) {
            (status, body) = await doGet(updated);
          }
        }
        if (status != 200 || _isAuthErrorResponse(status, body)) return null;
        try {
          final decoded = jsonDecode(body);
          if (decoded is Map<String, dynamic>) return decoded;
          if (decoded is Map) return Map<String, dynamic>.from(decoded);
        } catch (_) {}
        return null;
      }

      _ensureCacheSchemaUpgraded();

      final now = DateTime.now();
      // 动态生成覆盖“当月 + 上一学期 + 当前完整学年（含春夏/秋冬/短学期）”的滑窗月份列表
      final curMonthStr = '${now.year}-${now.month.toString().padLeft(2, '0')}';
      final prevMonthDt = DateTime(now.year, now.month - 1, 1);
      final nextMonthDt = DateTime(now.year, now.month + 1, 1);
      final prevMonthStr =
          '${prevMonthDt.year}-${prevMonthDt.month.toString().padLeft(2, '0')}';
      final nextMonthStr =
          '${nextMonthDt.year}-${nextMonthDt.month.toString().padLeft(2, '0')}';

      final orderedMonths = <String>[curMonthStr, prevMonthStr, nextMonthStr];
      // 滑窗：覆盖过去 9 个月至未来 6 个月（无论处在春夏或秋冬，都能兼顾上一学期与本学期全阶段）
      for (int offset = 0; offset >= -9; offset--) {
        final d = DateTime(now.year, now.month + offset, 1);
        final s = '${d.year}-${d.month.toString().padLeft(2, '0')}';
        if (!orderedMonths.contains(s)) orderedMonths.add(s);
      }
      for (int offset = 2; offset <= 6; offset++) {
        final d = DateTime(now.year, now.month + offset, 1);
        final s = '${d.year}-${d.month.toString().padLeft(2, '0')}';
        if (!orderedMonths.contains(s)) orderedMonths.add(s);
      }
      final academicStartYear = now.month >= 8 ? now.year : now.year - 1;
      final academicEndYear = academicStartYear + 1;
      if (!orderedMonths.contains('$academicStartYear-08')) {
        orderedMonths.add('$academicStartYear-08');
      }
      for (int m = 9; m <= 12; m++) {
        final s = '$academicStartYear-${m.toString().padLeft(2, '0')}';
        if (!orderedMonths.contains(s)) orderedMonths.add(s);
      }
      for (int m = 1; m <= 7; m++) {
        final s = '$academicEndYear-${m.toString().padLeft(2, '0')}';
        if (!orderedMonths.contains(s)) orderedMonths.add(s);
      }

      final foundCoursesMap = <String, Map<String, dynamic>>{};
      final foundSessions = <Map<String, dynamic>>[];

      Future<void> fetchOneMonth(String m) async {
        final unpadded = m.replaceFirstMapped(
          RegExp(r'^(\d{4})-0(\d)$'),
          (match) => '${match.group(1)}-${match.group(2)}',
        );
        final queryCandidates = unpadded != m ? [unpadded, m] : [m];
        final bases = <String>[_kZhiyunApiBaseUrl, _kZhiyunBaseUrl];

        for (final qMonth in queryCandidates) {
          Map<String, dynamic>? json;
          for (final base in bases) {
            try {
              final uri = Uri.parse(
                '$base/courseapi/v2/course-live/get-my-course-month?month=$qMonth&tenant_code=$_kTenantCode',
              );
              json = await fetchSyncJson(uri);
              if (json != null) break;
            } catch (e) {
              debugPrint('[ZhiyunService] 查询月份课程失败 ($qMonth @ $base): $e');
            }
          }
          if (json == null) continue;

          try {
            final rows = homeScheduleItems(json);
            if (rows.isEmpty) continue;
            final normMonth = _normalizeYearMonth(m);
            for (final c in rows) {
              final cid = c['course_id'] as String;
              final title = c['course_title'].toString();
              // 严禁把课程级 id 误当作课节 sub_id，否则会污染今日直播 sub_id 缓存
              var subId = c['sub_id']?.toString();
              if (subId == cid) {
                subId = null;
              }
              final startAt = _extractLessonDateFromItem(
                c,
              )?.millisecondsSinceEpoch;
              final endAt = parseZhiyunTimestamp(
                _rawEndAt(c),
              )?.millisecondsSinceEpoch;
              final teacher = c['teacher']?.toString();
              final termName = (c['term_name'] ?? c['semester_name'] ?? '')
                  .toString();

              if (title.trim().isNotEmpty) {
                final existing = foundCoursesMap.putIfAbsent(
                  cid,
                  () => {
                    'course_id': cid,
                    'course_title': title,
                    if (teacher != null && teacher.isNotEmpty)
                      'teacher': teacher,
                    if (termName.isNotEmpty) 'term_name': termName,
                    'active_months': <String>[],
                  },
                );
                if (termName.isNotEmpty &&
                    (existing['term_name']?.toString().isEmpty ?? true)) {
                  existing['term_name'] = termName;
                }
                final activeMonths = existing['active_months'] as List;
                if (!activeMonths.contains(normMonth)) {
                  activeMonths.add(normMonth);
                }
              }
              final dt = parseZhiyunTimestamp(startAt);
              if (dt != null) {
                final dKey =
                    '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
                if (subId != null && subId.isNotEmpty && subId != cid) {
                  _knownSubIds['${cid}_$dKey'] = subId;
                  _knownSubIds['${cid}_${dKey}_${dt.hour}'] = subId;
                  _knownSubIds['${cid}_${dKey}_${dt.hour}_${dt.minute}'] =
                      subId;
                }

                final roomName = _extractItemRoom(c);
                foundSessions.add({
                  'course_id': cid,
                  'course_title': title,
                  if (c['sub_title'] != null &&
                      c['sub_title'].toString().trim().isNotEmpty)
                    'sub_title': c['sub_title'].toString().trim(),
                  'sub_id': (subId != null && subId != cid) ? subId : '',
                  if (teacher != null && teacher.isNotEmpty) 'teacher': teacher,
                  if (roomName.isNotEmpty) 'room_name': roomName,
                  'start_at': startAt,
                  'end_at': endAt,
                  'date': dKey,
                  if (c['status'] != null) 'status': c['status'].toString(),
                  if (c['sub_status'] != null)
                    'sub_status': c['sub_status'].toString(),
                  if (c['live_status'] != null)
                    'live_status': c['live_status'].toString(),
                  if (c['is_live'] != null) 'is_live': c['is_live'],
                  if (c['playback'] != null) 'playback': c['playback'],
                  if (c['video_url'] != null) 'video_url': c['video_url'],
                  if (c['play_url'] != null) 'play_url': c['play_url'],
                  if (c['m3u8'] != null) 'm3u8': c['m3u8'],
                  if (c['replay_url'] != null) 'replay_url': c['replay_url'],
                  if (c['live_url'] != null) 'live_url': c['live_url'],
                  if (c['has_replay'] != null) 'has_replay': c['has_replay'],
                  if (c['is_replay'] != null) 'is_replay': c['is_replay'],
                  'status_label': c['status_label']?.toString() ?? '',
                  'month': normMonth,
                });
              }
            }
            // 成功解析出 list 结构，无需再用补零月份重复请求
            break;
          } catch (e) {
            debugPrint('[ZhiyunService] 查询月份课程失败 ($qMonth): $e');
          }
        }
      }

      // 并发分批拉取全部月份（确保 9 月秋学期课程不会被串行超时丢弃）
      for (int i = 0; i < orderedMonths.length; i += 4) {
        final batch = orderedMonths.sublist(
          i,
          i + 4 > orderedMonths.length ? orderedMonths.length : i + 4,
        );
        await Future.wait(batch.map(fetchOneMonth));
      }

      // 额外尝试调用用户主页选课接口 (vlabpassportapi，优先 yjapi，其次 classroom，兼容 code=1000/params)
      try {
        Map<String, dynamic>? pJson;
        for (final base in const [_kZhiyunApiBaseUrl, _kZhiyunBaseUrl]) {
          final profileUri = Uri.parse(
            '$base/courseapi/vlabpassportapi/v1/account-profile/course?tenant_code=$_kTenantCode',
          );
          pJson = await fetchSyncJson(profileUri, allowRefresh: false);
          if (pJson != null) break;
        }
        if (pJson != null) {
          final pCode = pJson['code']?.toString();
          if (pCode == '1000' ||
              pCode == '200' ||
              pCode == '0' ||
              pJson['success'] == true) {
            final pData = pJson['params'] ?? pJson['data'] ?? pJson['result'];
            final pList = pData is List
                ? pData
                : (pData is Map
                      ? (pData['list'] ?? pData['models'] ?? pData['rows'])
                      : null);
            if (pList is List) {
              for (final item in pList) {
                if (item is Map) {
                  if (isCourseOffShelfMeta(item)) continue;
                  final cid =
                      item['course_id']?.toString() ?? item['id']?.toString();
                  final title =
                      item['course_name']?.toString() ??
                      item['course_title']?.toString() ??
                      item['title']?.toString();
                  final teacher =
                      item['teacher']?.toString() ??
                      item['realname']?.toString();
                  final termName =
                      (item['term_name'] ?? item['semester_name'] ?? '')
                          .toString();
                  if (cid != null &&
                      cid.isNotEmpty &&
                      title != null &&
                      title.isNotEmpty) {
                    final existing = foundCoursesMap.putIfAbsent(
                      cid,
                      () => {
                        'course_id': cid,
                        'course_title': title,
                        if (teacher != null && teacher.isNotEmpty)
                          'teacher': teacher,
                        if (termName.isNotEmpty) 'term_name': termName,
                        'active_months': <String>[],
                      },
                    );
                    if (termName.isNotEmpty &&
                        (existing['term_name']?.toString().isEmpty ?? true)) {
                      existing['term_name'] = termName;
                    }
                    if (teacher != null &&
                        teacher.isNotEmpty &&
                        (existing['teacher']?.toString().isEmpty ?? true)) {
                      existing['teacher'] = teacher;
                    }
                  }
                }
              }
            }
          }
        }
      } catch (e) {
        debugPrint('[ZhiyunService] 查询个人课程列表失败: $e');
      }

      final box = _getHiveBox();
      int count = 0;
      final assignedCleaned = <String>{};

      // 排序：当前学期/当月课程高优写入裸 Key，同时按半学期作用域分别缓存，防止秋/冬同名课程相互覆盖
      final sortedCourses = foundCoursesMap.values.toList()
        ..sort((a, b) {
          final aActive =
              (a['active_months'] as List?)?.contains(curMonthStr) == true
              ? 1
              : 0;
          final bActive =
              (b['active_months'] as List?)?.contains(curMonthStr) == true
              ? 1
              : 0;
          return bActive.compareTo(aActive);
        });

      for (final entry in sortedCourses) {
        final cid = entry['course_id'] as String;
        final title = entry['course_title'] as String;
        final cleaned = cleanCourseName(title);
        final normalized = normalizeCourseName(title);
        final core = extractCoreCourseName(title);
        final coreNormalized = normalizeCourseName(core);

        if (isExplicitlyUnbound(title) ||
            isExplicitlyUnbound(cleaned) ||
            isExplicitlyUnbound(normalized) ||
            (core.isNotEmpty && isExplicitlyUnbound(core)) ||
            (coreNormalized.isNotEmpty &&
                isExplicitlyUnbound(coreNormalized))) {
          continue;
        }

        // 推导该课程所属的学年半学期作用域并持久化，避免春/夏/秋/冬同名课程相互覆盖
        final termStr = entry['term_name']?.toString() ?? '';
        final parsedTerm = _parseYearAndTerm(termStr);
        final months =
            (entry['active_months'] as List?)
                ?.map((e) => _normalizeYearMonth(e.toString()))
                .toList() ??
            const <String>[];
        final entryHalf =
            _extractHalfTagFromText(
              '$title $termStr',
              defaultTerm: parsedTerm.term,
            ) ??
            _inferHalfFromMonths(
              months,
              defaultTerm: parsedTerm.term,
              termText: termStr,
            );
        int entryYearStart = parsedTerm.yearStart ?? academicStartYear;
        if (parsedTerm.yearStart == null && months.isNotEmpty) {
          final ymParts = months.first.split('-');
          final y = int.tryParse(ymParts.first);
          final m = ymParts.length > 1 ? int.tryParse(ymParts[1]) : null;
          if (y != null && m != null) {
            entryYearStart = m >= 8 ? y : y - 1;
          }
        }
        if (entryHalf != null) {
          final scopedKey = '${cleaned}__${entryYearStart}_$entryHalf';
          _userCourseIds[scopedKey] = cid;
          if (box != null) {
            await box.put('zhiyun_cid_$scopedKey', cid);
          }
        }

        // 高优当季课程优先写入默认裸 Key，已绑定的当季课程不被后续旧课覆盖
        if (assignedCleaned.add(cleaned)) {
          _userCourseIds[cleaned] = cid;
          _userCourseIds[title] = cid;
          _userCourseIds[normalized] = cid;
          if (core.isNotEmpty) _userCourseIds[core] = cid;
          if (coreNormalized.isNotEmpty) _userCourseIds[coreNormalized] = cid;

          if (box != null) {
            await box.put('zhiyun_cid_$cleaned', cid);
            await box.put('zhiyun_cid_$title', cid);
            await box.put('zhiyun_cid_$normalized', cid);
            if (core.isNotEmpty) await box.put('zhiyun_cid_$core', cid);
            if (coreNormalized.isNotEmpty) {
              await box.put('zhiyun_cid_$coreNormalized', cid);
            }
          }
          count++;
        }
      }

      if (box != null) {
        if (foundCoursesMap.isNotEmpty) {
          await box.put(
            'zhiyun_my_courses',
            jsonEncode(foundCoursesMap.values.toList()),
          );
        }
        if (foundSessions.isNotEmpty) {
          await box.put('zhiyun_my_sessions', jsonEncode(foundSessions));
        }
        // 仅在真实同步到课程或课节时刷新 12 小时冷却时间戳，避免鉴权/网络异常锁死后续重试
        if (foundCoursesMap.isNotEmpty || foundSessions.isNotEmpty) {
          await box.put(
            'zhiyun_my_courses_time',
            DateTime.now().toIso8601String(),
          );
        }
      }

      debugPrint('[ZhiyunService] 从“我的课程”成功同步 $count 门专属课程 ID');
      _logZhiyun(
        'sync',
        '成功同步智云课程 $count 门（排课记录 ${foundSessions.length} 条）',
      );
      return count;
    } catch (e, stack) {
      debugPrint('[ZhiyunService] 同步“我的课程”发生异常: $e\n$stack');
      _logZhiyun(
        'sync',
        '同步智云课程异常: $e',
        level: CelechronLogLevel.warning,
      );
      return 0;
    } finally {
      client.close(force: true);
    }
  }

  /// 容错解析 HTTP 响应的 `Set-Cookie` 头：
  /// 智云 `tgmedia.cmc.zju.edu.cn/index.php?r=auth/get-info` 会下发非标 `SameSite` 属性
  /// （导致 `dart:io` 原生 `resp.cookies` 抛出 `HttpException: 'SameSite' value should be one of 'Lax', 'Strict' or 'None'`）。
  /// 直接从 `resp.headers[HttpHeaders.setCookieHeader]` 逐条解析，确保在所有端稳定提取 `_token` / `JWTUser` / 会话 Cookie。
  @visibleForTesting
  static List<Cookie> parseSetCookieHeaders(List<String>? rawHeaders) {
    if (rawHeaders == null || rawHeaders.isEmpty) return const [];
    final result = <Cookie>[];
    for (final raw in rawHeaders) {
      final segments = raw.split(';');
      if (segments.isEmpty) continue;
      final first = segments.first.trim();
      final eq = first.indexOf('=');
      if (eq <= 0) continue;
      final name = first.substring(0, eq).trim();
      var value = first.substring(eq + 1).trim();
      if (name.isEmpty) continue;
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      final cookie = Cookie(name, value);
      for (var i = 1; i < segments.length; i++) {
        final attr = segments[i].trim();
        if (attr.isEmpty) continue;
        final aEq = attr.indexOf('=');
        final attrName = (aEq < 0 ? attr : attr.substring(0, aEq))
            .trim()
            .toLowerCase();
        final attrVal = aEq < 0 ? '' : attr.substring(aEq + 1).trim();
        switch (attrName) {
          case 'domain':
            if (attrVal.isNotEmpty) cookie.domain = attrVal;
            break;
          case 'path':
            if (attrVal.isNotEmpty) cookie.path = attrVal;
            break;
          case 'max-age':
            final sec = int.tryParse(attrVal);
            if (sec != null) cookie.maxAge = sec;
            break;
          case 'expires':
            if (attrVal.isNotEmpty) {
              try {
                cookie.expires = HttpDate.parse(attrVal);
              } catch (_) {}
            }
            break;
          case 'httponly':
            cookie.httpOnly = true;
            break;
          case 'secure':
            cookie.secure = true;
            break;
          case 'samesite':
            // 显式容忍非标/空/小写 SameSite 值，避免抛出 HttpException
            final lowerSameSite = attrVal.toLowerCase();
            if (lowerSameSite == 'lax') {
              cookie.sameSite = SameSite.lax;
            } else if (lowerSameSite == 'strict') {
              cookie.sameSite = SameSite.strict;
            } else if (lowerSameSite == 'none') {
              cookie.sameSite = SameSite.none;
            }
            break;
        }
      }
      result.add(cookie);
    }
    return result;
  }

  /// 执行智云 CAS 认证握手并提取经 /courseapi/userapi/v1/infosimple 实测验证的 Authorization Token
  static Future<String?> _loginZhiyunCas(
    HttpClient httpClient,
    Cookie ssoCookie,
  ) async {
    String? extractTokenFromUri(Uri uri) {
      final qToken =
          sanitizeZhiyunToken(uri.queryParameters['token']) ??
          sanitizeZhiyunToken(uri.queryParameters['_token']);
      if (qToken != null && qToken.isNotEmpty) return qToken;
      if (uri.fragment.isNotEmpty) {
        final qIdx = uri.fragment.indexOf('?');
        if (qIdx >= 0 && qIdx + 1 < uri.fragment.length) {
          try {
            final fragParams = Uri.splitQueryString(
              uri.fragment.substring(qIdx + 1),
            );
            final fToken =
                sanitizeZhiyunToken(fragParams['token']) ??
                sanitizeZhiyunToken(fragParams['_token']);
            if (fToken != null && fToken.isNotEmpty) return fToken;
          } catch (_) {}
        }
      }
      return null;
    }

    Future<
      ({
        String? token,
        bool verified,
        String? rawCookie,
        String? cookieHeader,
      })
    >
    runHandshake(Uri startUri) async {
      final cookieJar =
          <String, ({Cookie cookie, String domain, bool hostOnly})>{};

      void storeCookie(Cookie c, Uri source) {
        final rawDomain = (c.domain ?? '').trim().toLowerCase();
        final hostOnly = rawDomain.isEmpty;
        final normalizedDomain = hostOnly
            ? source.host.toLowerCase()
            : rawDomain.replaceFirst(RegExp(r'^\.'), '');
        final key = '${c.name}|$normalizedDomain|$hostOnly';
        final now = DateTime.now();
        final isExpired =
            c.value.trim().isEmpty ||
            c.value.trim().toLowerCase() == 'deleted' ||
            (c.maxAge != null && c.maxAge! <= 0) ||
            (c.expires != null && c.expires!.isBefore(now));
        if (isExpired) {
          cookieJar.remove(key);
          return;
        }
        cookieJar[key] = (
          cookie: c,
          domain: normalizedDomain,
          hostOnly: hostOnly,
        );
      }

      List<Cookie> cookiesFor(Uri uri) {
        final host = uri.host.toLowerCase();
        final isZjuam = host == 'zjuam.zju.edu.cn';
        // 按 Cookie 名去重，hostOnly / 更长域名优先，避免不同子域同名 PHPSESSID 串用；
        // 同时隔离 ZJUAM 与智云 Cookie：iPlanetDirectoryPro 仅发给 zjuam，
        // tgmedia 下发的 user_agent/temp_url/tenant_code 不发给 zjuam。
        final matched =
            <String, ({Cookie cookie, String domain, bool hostOnly})>{};
        for (final rec in cookieJar.values) {
          final cName = rec.cookie.name.trim();
          if (cName == 'iPlanetDirectoryPro' && !isZjuam) continue;
          if (isZjuam &&
              (cName == 'user_agent' ||
                  cName == 'temp_url' ||
                  cName == 'tenant_code' ||
                  cName == 'PHPSESSID')) {
            continue;
          }
          final isMatch = rec.hostOnly
              ? host == rec.domain
              : (host == rec.domain || host.endsWith('.${rec.domain}'));
          if (!isMatch) continue;
          final existing = matched[cName];
          if (existing == null ||
              (rec.hostOnly && !existing.hostOnly) ||
              rec.domain.length > existing.domain.length) {
            matched[cName] = rec;
          }
        }
        return matched.values.map((e) => e.cookie).toList();
      }

      final trustedSso = Cookie(ssoCookie.name, ssoCookie.value)
        ..domain = 'zjuam.zju.edu.cn'
        ..path = '/';
      storeCookie(trustedSso, Uri.parse('https://zjuam.zju.edu.cn/'));

      var current = startUri;
      String? token;
      String? rawSignedTokenCookie;

      for (var hop = 0; hop < 24; hop++) {
        final isZjuamHost = current.host.toLowerCase() == 'zjuam.zju.edu.cn';
        final isCasLoginService =
            isZjuamHost &&
            current.path == '/cas/login' &&
            (current.queryParameters['service']?.isNotEmpty ?? false);
        // zjuam /cas/login?service=... 单独仅携带 iPlanetDirectoryPro 换取 ST，
        // 避免污染 /cas/oauth2.0/authorize 刚建立的 JSESSIONID。
        final outgoing = isCasLoginService
            ? <Cookie>[Cookie(ssoCookie.name, ssoCookie.value)]
            : cookiesFor(current);
        final req = await httpClient
            .getUrl(current)
            .timeout(const Duration(seconds: 8));
        req.followRedirects = false;
        // 关键：ZJUAM 将 iPlanetDirectoryPro 与登录时的 User-Agent 绑定，
        // 请求 zjuam.zju.edu.cn 时必须沿用与 ZjuAm.getSsoCookie 一致的默认 User-Agent，
        // 绝不能覆写为浏览器 UA，否则 CAS 会静默返回 200 登录页！
        if (!isZjuamHost) {
          req.headers.set('User-Agent', _kBrowserUserAgent);
          req.headers.set(
            'Accept',
            'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
          );
        }
        req.cookies.addAll(outgoing);

        final resp = await req.close().timeout(const Duration(seconds: 8));
        _syncServerClockFromResponse(resp);

        final rawSetCookieHeaders =
            resp.headers[HttpHeaders.setCookieHeader] ?? const <String>[];
        final parsedRespCookies = parseSetCookieHeaders(rawSetCookieHeaders);
        final cookieNames = parsedRespCookies.map((c) {
          final n = c.name.trim();
          if (n == '_token') {
            return '$n(empty=${isEmptyYiiTokenCookie(c.value)},len=${c.value.length})';
          }
          return n;
        }).toList();
        final rawSetCookieCount = rawSetCookieHeaders.length;

        final xAuthHeader = sanitizeZhiyunToken(
          resp.headers.value('x-auth-token'),
        );
        if (xAuthHeader != null && xAuthHeader.isNotEmpty) {
          token = xAuthHeader;
        }

        for (final c in parsedRespCookies) {
          // /cas/login 换票响应的 JSESSIONID 不覆盖 oauth2.0/authorize 的会话 JSESSIONID
          if (!isCasLoginService) {
            storeCookie(c, current);
          }
          final cName = c.name.trim();
          final raw = c.value;
          if (cName == 'JWTUser' && raw.trim().isNotEmpty) {
            // JWTUser 是智云用户元数据 JSON（id / account / tenant_id），并非 Bearer Token
            try {
              final decodedUser = jsonDecode(Uri.decodeComponent(raw));
              if (decodedUser is Map) {
                final uid = (decodedUser['id'] ?? decodedUser['user_id'])
                    ?.toString()
                    .trim();
                final acc = (decodedUser['account'] ?? decodedUser['username'])
                    ?.toString()
                    .trim();
                final tid =
                    (decodedUser['tenant_id'] ?? decodedUser['tenant_code'])
                        ?.toString()
                        .trim();
                if (uid != null && uid.isNotEmpty) _cachedZhiyunUserId = uid;
                if (acc != null && acc.isNotEmpty) _cachedZhiyunAccount = acc;
                if (tid != null && tid.isNotEmpty) _cachedZhiyunTenantId = tid;
              }
            } catch (_) {}
            continue;
          }
          final extracted = extractZhiyunTokenFromCookieValue(cName, raw);
          if (extracted != null && extracted.isNotEmpty) {
            // 后置节点（如 yjapi.cmc.zju.edu.cn/casapi）签发的有效 _token 覆盖前置跳板节点，
            // 同时彻底忽略 s:0:"" 空签名占位 Cookie
            token = extracted;
            if (cName == '_token' &&
                raw.trim().isNotEmpty &&
                !isEmptyYiiTokenCookie(raw)) {
              rawSignedTokenCookie = raw.trim();
            }
          }
        }

        final curUriToken = extractTokenFromUri(current);
        if (curUriToken != null) {
          token = curUriToken;
        }

        final loc = resp.headers.value(HttpHeaders.locationHeader);
        _logZhiyun(
          'authHop',
          'hop=$hop sent=[${outgoing.map((c) => c.name).join(",")}] '
          'recv=[${cookieNames.join(",")}] rawSC=$rawSetCookieCount '
          'hasToken=${token != null && token.isNotEmpty}',
          level: CelechronLogLevel.debug,
          requestUri: current,
          statusCode: resp.statusCode,
          location: loc,
        );
        if (resp.isRedirect && loc != null && loc.isNotEmpty) {
          await resp.drain();
          var resolved = current.resolve(loc);
          if (resolved.scheme == 'http' &&
              resolved.host.toLowerCase() == 'zjuam.zju.edu.cn' &&
              resolved.path == '/cas/oauth2.0/callbackAuthorize') {
            resolved = resolved.replace(scheme: 'https');
          }
          current = resolved;
          final nextUriToken = extractTokenFromUri(current);
          if (nextUriToken != null) {
            token = nextUriToken;
          }
        } else {
          final body = await resp.transform(utf8.decoder).join();
          final titleMatch = RegExp(
            r'<title[^>]*>([^<]{1,80})</title>',
            caseSensitive: false,
          ).firstMatch(body);
          final hasMetaRefresh = RegExp(
            r'http-equiv\s*=\s*["\x27]?refresh',
            caseSensitive: false,
          ).hasMatch(body);
          final hasForm = RegExp(
            r'<form\b',
            caseSensitive: false,
          ).hasMatch(body);
          final hasScriptRedirect = RegExp(
            r'location\s*(?:\.href|\.replace)?\s*[=(]',
            caseSensitive: false,
          ).hasMatch(body);
          _logZhiyun(
            'authHopBody',
            'hop=$hop bodyLen=${body.length} title=${titleMatch?.group(1)?.trim() ?? "-"} '
            'metaRefresh=$hasMetaRefresh form=$hasForm jsLoc=$hasScriptRedirect',
            level: CelechronLogLevel.debug,
            requestUri: current,
            statusCode: resp.statusCode,
          );
          final metaMatch = RegExp(
            r'''<meta\b[^>]*http-equiv=["']?refresh["']?[^>]*content=["']\s*\d+\s*;\s*url=([^"'>\s]+)''',
            caseSensitive: false,
          ).firstMatch(body);
          if (metaMatch != null && metaMatch.group(1) != null) {
            final nextHref = metaMatch.group(1)!.replaceAll('&amp;', '&');
            current = current.resolve(nextHref);
            final nextUriToken = extractTokenFromUri(current);
            if (nextUriToken != null) token = nextUriToken;
            continue;
          }
          if (body.length < 8192) {
            final jsMatch =
                RegExp(
                  r'''(?:window\.|self\.|top\.)?location(?:\.href)?\s*=\s*["']([^"']+)["']''',
                  caseSensitive: false,
                ).firstMatch(body) ??
                RegExp(
                  r'''location\.replace\(\s*["']([^"']+)["']\s*\)''',
                  caseSensitive: false,
                ).firstMatch(body);
            final rawTarget = jsMatch?.group(1)?.trim();
            if (rawTarget != null &&
                (rawTarget.startsWith('https://') ||
                    rawTarget.startsWith('http://') ||
                    rawTarget.startsWith('/'))) {
              final unescaped = rawTarget
                  .replaceAll(r'\/', '/')
                  .replaceAll('&amp;', '&');
              final resolved = current.resolve(unescaped);
              if (resolved != current) {
                current = resolved;
                final nextUriToken = extractTokenFromUri(current);
                if (nextUriToken != null) token = nextUriToken;
                continue;
              }
            }
          }
          break;
        }
      }

      // 整理智云会话全量 Cookie（含 JWTUser、非空签名 _token、login_cmc_id、tenant_code 等，剔除空 s:0:"" 占位壳）
      final sessionCookies = <String, String>{};
      for (final rec in cookieJar.values) {
        final c = rec.cookie;
        final cName = c.name.trim();
        final cVal = c.value.trim();
        if (cName.isEmpty ||
            cVal.isEmpty ||
            cName == 'iPlanetDirectoryPro' ||
            cName == 'JSESSIONID' ||
            cName == '_csrf' ||
            rec.domain.contains('zjuam.zju.edu.cn')) {
          continue;
        }
        if (cName == '_token' && isEmptyYiiTokenCookie(cVal)) {
          continue;
        }
        sessionCookies[cName] = cVal;
      }

      token = sanitizeZhiyunToken(token);
      if (token == null || token.isEmpty) {
        token =
            extractZhiyunTokenFromCookieValue(
              '_token',
              sessionCookies['_token'] ?? '',
            ) ??
            extractZhiyunTokenFromCookieValue(
              'token',
              sessionCookies['token'] ?? '',
            );
      }

      final serializedJar = sessionCookies.isNotEmpty
          ? sessionCookies.entries
                .map((e) => '${e.key}=${e.value}')
                .join('; ')
          : null;

      var verified = false;
      if (token != null && token.isNotEmpty) {
        final prevHeader = _cachedZhiyunCookieHeader;
        final prevRawCookie = _cachedRawTokenCookie;
        if (serializedJar != null && serializedJar.isNotEmpty) {
          _cachedZhiyunCookieHeader = serializedJar;
        }
        if (rawSignedTokenCookie != null && rawSignedTokenCookie.isNotEmpty) {
          _cachedRawTokenCookie = rawSignedTokenCookie;
        }
        verified = await _probeZhiyunUserInfo(httpClient, token);
        if (!verified) {
          _cachedZhiyunCookieHeader = prevHeader;
          _cachedRawTokenCookie = prevRawCookie;
        }
      }

      return (
        token: token,
        verified: verified,
        rawCookie: rawSignedTokenCookie,
        cookieHeader: serializedJar,
      );
    }

    try {
      // 严格遵循智云课堂前端 loginNowCmc 实际认证链路：
      // 1. 首选 auType=cmc（贯穿 tgmedia -> passport -> yjapi/casapi，签发 /courseapi/* 认可的正式 Token）；
      // 2. 次选直连 yjapi.cmc.zju.edu.cn/casapi；
      // 3. 兜底回退旧版 auType=，且每一路均以 /courseapi/userapi/v1/infosimple 实测通过为准。
      final handshakeCandidates = <Uri>[
        Uri.parse(
          'https://tgmedia.cmc.zju.edu.cn/index.php?r=auth/login&auType=cmc&tenant_code=112&forward=https%3A%2F%2Fclassroom.zju.edu.cn%2F',
        ),
        Uri.parse(
          'https://yjapi.cmc.zju.edu.cn/casapi/index.php?r=auth/login&tenant_code=112&forward=https%3A%2F%2Fclassroom.zju.edu.cn%2F',
        ),
        Uri.parse(
          'https://tgmedia.cmc.zju.edu.cn/index.php?r=auth/login&auType=&tenant_code=112&forward=https%3A%2F%2Fclassroom.zju.edu.cn%2F',
        ),
      ];

      ({
        String? token,
        bool verified,
        String? rawCookie,
        String? cookieHeader,
      })?
      unverifiedCandidate;

      for (final candidateUri in handshakeCandidates) {
        final res = await runHandshake(candidateUri);
        if (res.verified && res.token != null && res.token!.isNotEmpty) {
          _cachedZhiyunToken = res.token;
          final box = _getHiveBox();
          box?.put('zhiyun_token', res.token);
          if (res.cookieHeader != null && res.cookieHeader!.isNotEmpty) {
            _cachedZhiyunCookieHeader = res.cookieHeader;
            box?.put('zhiyun_cookie_header', res.cookieHeader);
          }
          if (res.rawCookie != null && res.rawCookie!.isNotEmpty) {
            _cachedRawTokenCookie = res.rawCookie;
            box?.put('zhiyun_raw_token_cookie', res.rawCookie);
          }
          _logZhiyun('auth', '智云 CAS 认证握手成功并通过 infosimple 校验');
          return res.token;
        }
        if (unverifiedCandidate == null &&
            res.token != null &&
            res.token!.isNotEmpty) {
          unverifiedCandidate = res;
        }
      }

      if (unverifiedCandidate != null &&
          unverifiedCandidate.token != null &&
          unverifiedCandidate.token!.isNotEmpty) {
        _cachedZhiyunToken = unverifiedCandidate.token;
        final box = _getHiveBox();
        box?.put('zhiyun_token', unverifiedCandidate.token);
        if (unverifiedCandidate.cookieHeader != null &&
            unverifiedCandidate.cookieHeader!.isNotEmpty) {
          _cachedZhiyunCookieHeader = unverifiedCandidate.cookieHeader;
          box?.put('zhiyun_cookie_header', unverifiedCandidate.cookieHeader);
        }
        if (unverifiedCandidate.rawCookie != null &&
            unverifiedCandidate.rawCookie!.isNotEmpty) {
          _cachedRawTokenCookie = unverifiedCandidate.rawCookie;
          box?.put('zhiyun_raw_token_cookie', unverifiedCandidate.rawCookie);
        }
        _logZhiyun(
          'auth',
          '智云 CAS 握手已提取候选 Token（infosimple 未响应，按候选降级）',
          level: CelechronLogLevel.warning,
        );
        return unverifiedCandidate.token;
      }

      _logZhiyun(
        'auth',
        '智云 CAS 认证握手未获取到有效 Token',
        level: CelechronLogLevel.warning,
      );
      return null;
    } catch (e) {
      debugPrint('[ZhiyunService] CAS 认证握手异常: $e');
      _logZhiyun(
        'auth',
        '智云 CAS 认证握手异常: $e',
        level: CelechronLogLevel.warning,
      );
      return null;
    }
  }

  /// 调起外部浏览器打开指定直达链接
  static Future<bool> openUrl(String url) async {
    try {
      return await launchUrlString(url, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('打开智云课堂链接失败: $e');
      return false;
    }
  }

  /// 调起外部浏览器打开指定课程的智云课堂页面
  static Future<bool> openCourse(String courseName) async {
    final cleaned = cleanCourseName(courseName);
    final courseId = getKnownCourseId(cleaned);
    final url = courseId != null
        ? buildCourseLivingroomUrl(courseId)
        : buildSearchContentUrl(courseName);
    return await openUrl(url);
  }

  /// 复制课程直达链接到剪贴板
  static Future<void> copyCourseLink(
    BuildContext context,
    String courseName,
  ) async {
    final cleaned = cleanCourseName(courseName);
    final courseId = getKnownCourseId(cleaned);
    final url = courseId != null
        ? buildCourseLivingroomUrl(courseId)
        : buildSearchContentUrl(courseName);
    await Clipboard.setData(ClipboardData(text: url));
  }

  static String? _normalizeStreamUrl(String? rawUrl) {
    if (rawUrl == null) return null;
    var url = rawUrl.trim();
    if (url.isEmpty) return null;
    if (url.startsWith('//')) url = 'https:$url';
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return null;
    }
    final lower = url.toLowerCase();
    // 过滤智云已知无效直播分支与非音视频静态资源（缩略图/封面/文档等）
    if (lower.contains('livepgcabroad') ||
        RegExp(r'_lhd\.m3u8(\?|$)', caseSensitive: false).hasMatch(lower) ||
        RegExp(
          r'\.(jpg|jpeg|png|webp|gif|svg|ico|bmp|json|txt|vtt|srt|pdf)(\?|$)',
          caseSensitive: false,
        ).hasMatch(lower)) {
      return null;
    }
    // livepgc.cmc.zju.edu.cn 原生支持 HTTPS，统一升级以避免 iOS ATS 与移动端混合内容拦截
    if (lower.startsWith('http://livepgc.cmc.zju.edu.cn/')) {
      url = 'https://${url.substring(7)}';
    }
    return url;
  }

  static int _streamPriority(ZhiyunStreamOption option) {
    final u = option.url.toLowerCase();
    var score = 0;
    if (u.startsWith('https://')) score += 100;
    if (u.contains('.m3u8')) {
      score += 50;
    } else if (u.contains('.mp4')) {
      score += 40;
    } else if (u.contains('.flv')) {
      score += 10;
    }
    if (u.contains('vod.cmc.zju.edu.cn')) {
      score += 10;
    } else if (u.contains('resource.cmc.zju.edu.cn')) {
      score += 5;
    }
    return score;
  }

  /// 获取智云课堂单节课的直播/回放流媒体地址（MP4 / HLS m3u8）
  ///
  /// 参考开源项目：
  /// - Anchorite-no/zju-skill-public (`courseapi/v3/portal-home-setting/get-sub-info`)
  /// - PeiPei233/zju-learning-assistant (`courseapi/index.php/v2/meta/getscreenstream`)
  /// - Lucent-Snow/zju-scholar
  static Future<List<ZhiyunStreamOption>> fetchLessonStreams({
    required String courseId,
    required String subId,
    bool preferLive = false,
  }) async {
    final client = createHttpClient();
    final replayStreams = <ZhiyunStreamOption>[];
    final liveStreams = <ZhiyunStreamOption>[];
    final seenUrls = <String>{};
    final seenCanonicalUrls = <String>{};
    final deferredFlvToHls = <({String label, String flvUrl})>[];
    final openSignSynthesizedUrls = <String>{};

    String getCanonicalStreamKey(String raw) {
      try {
        final u = Uri.parse(raw);
        return '${u.scheme}://${u.host}${u.path}'.toLowerCase();
      } catch (_) {
        return raw.split('?').first.toLowerCase();
      }
    }

    void addStream(String label, String? rawUrl, {bool isLive = false}) {
      final rawTrimmed = rawUrl?.trim() ?? '';
      final normalized = _normalizeStreamUrl(rawUrl);
      if (normalized == null) return;
      final canonicalKey = getCanonicalStreamKey(normalized);
      if (!seenCanonicalUrls.add(canonicalKey)) {
        return;
      }
      final selfSigned = isSelfSignedLiveCdnUrl(normalized, isLive: isLive);
      var signedUrl = selfSigned
          ? normalized
          : signPlayUrl(normalized, isLive: isLive);
      if (isLive && !selfSigned) {
        signedUrl = appendTokenToUrl(signedUrl, null);
      }
      if (seenUrls.add(signedUrl)) {
        final option = ZhiyunStreamOption(
          label: label,
          url: signedUrl,
          isLive: isLive,
        );
        if (isLive) {
          liveStreams.add(option);
        } else {
          replayStreams.add(option);
        }
      }
      // 智云 livepgc 服务端常下发 http:// 地址；除主选 https:// 外同步保留原始 http:// 作为自动切换候选，
      // 防止部分校园网节点 443 证书链异常导致原生播放器 SSL 握手失败。
      if (isLive &&
          rawTrimmed.toLowerCase().startsWith(
            'http://livepgc.cmc.zju.edu.cn/',
          )) {
        final rawHttpKey = getCanonicalStreamKey(rawTrimmed);
        if (seenCanonicalUrls.add(rawHttpKey) && seenUrls.add(rawTrimmed)) {
          liveStreams.add(
            ZhiyunStreamOption(
              label: '$label (HTTP直连)',
              url: rawTrimmed,
              isLive: true,
            ),
          );
        }
      }
      // 若直播流仅返回 HTTP-FLV (.flv) 且非陈旧 auth_key，记录待真实接口流收集完毕后补充 .m3u8 候选
      if (isLive &&
          !selfSigned &&
          RegExp(r'\.flv(\?|$)', caseSensitive: false).hasMatch(normalized)) {
        deferredFlvToHls.add((label: label, flvUrl: normalized));
      }
    }

    dynamic decodeMultiRateOrJson(String raw) {
      var trimmed = raw.trim();
      final prefixMatch = RegExp(
        r'^mu(?:tl|lt)i-rate:\s*',
        caseSensitive: false,
      ).firstMatch(trimmed);
      if (prefixMatch != null) {
        trimmed = trimmed.substring(prefixMatch.end).trim();
      }
      if ((trimmed.startsWith('[') && trimmed.endsWith(']')) ||
          (trimmed.startsWith('{') && trimmed.endsWith('}'))) {
        try {
          return jsonDecode(trimmed);
        } catch (_) {}
      }
      return null;
    }

    void extractDynamicUrls(
      String label,
      dynamic node, {
      required bool isLive,
      int depth = 0,
    }) {
      if (node == null || depth > 5) return;
      if (node is String) {
        final decoded = decodeMultiRateOrJson(node);
        if (decoded != null) {
          extractDynamicUrls(label, decoded, isLive: isLive, depth: depth + 1);
          return;
        }
        addStream(label, node, isLive: isLive);
        return;
      }
      if (node is List) {
        for (var i = 0; i < node.length; i++) {
          final item = node[i];
          if (item is Map) {
            final itemTitle =
                item['title']?.toString() ??
                item['name']?.toString() ??
                item['rate']?.toString() ??
                (node.length > 1 ? '$label ${i + 1}' : label);
            final direct =
                item['m3u8']?.toString() ??
                item['hls_url']?.toString() ??
                item['hls']?.toString() ??
                item['url']?.toString() ??
                item['play_url']?.toString() ??
                item['video_url']?.toString() ??
                item['preview_url']?.toString() ??
                item['file_url']?.toString() ??
                item['flv']?.toString() ??
                item['file_name']?.toString();
            if (direct != null && direct.trim().isNotEmpty) {
              extractDynamicUrls(
                itemTitle,
                direct,
                isLive: isLive,
                depth: depth + 1,
              );
            } else {
              extractDynamicUrls(
                itemTitle,
                item,
                isLive: isLive,
                depth: depth + 1,
              );
            }
          } else {
            extractDynamicUrls(
              node.length > 1 ? '$label ${i + 1}' : label,
              item,
              isLive: isLive,
              depth: depth + 1,
            );
          }
        }
        return;
      }
      if (node is Map) {
        var matchedNamedKey = false;
        for (final key in [
          'm3u8',
          'hls_url',
          'hls',
          'stream_m3u8',
          'stream_url',
          'pull_url',
          'url',
          'play_url',
          'video_url',
          'preview_url',
          'file_url',
          'file_name',
          'path',
          'mp4',
          'flv',
          'stream_flv',
          'play_addres_arr',
          'contents',
        ]) {
          if (!node.containsKey(key)) continue;
          final v = node[key];
          if (v == null) continue;
          matchedNamedKey = true;
          var subLabel = label;
          if (key.contains('flv') && !subLabel.contains('FLV')) {
            subLabel = '$subLabel (FLV)';
          } else if ((key.contains('m3u8') || key.contains('hls')) &&
              !subLabel.contains('HLS')) {
            subLabel = '$subLabel (HLS)';
          }
          extractDynamicUrls(subLabel, v, isLive: isLive, depth: depth + 1);
        }
        // 兼容智云以索引键（"0"/"1"/"4"）或线路名（"默认"）映射的 playurl / video_list / play_addres_arr / file_list
        if (!matchedNamedKey) {
          const ignoredKeys = {
            'thumb',
            'thumbnail',
            'webp_path',
            'pic',
            'cover',
            'image',
            'img',
            'poster',
            'avatar',
            'icon',
            'trans_socket_url',
            'download_url',
          };
          for (final entry in node.entries) {
            final k = entry.key.toString().trim();
            final kl = k.toLowerCase();
            if (ignoredKeys.contains(kl) ||
                kl.contains('thumb') ||
                kl.contains('webp') ||
                kl.contains('socket')) {
              continue;
            }
            final v = entry.value;
            if (v == null) continue;
            final isGenericKey =
                k.isEmpty || k == '默认' || RegExp(r'^\d+$').hasMatch(k);
            final entryLabel = isGenericKey ? label : '$label ($k)';
            if (v is String || v is Map || v is List) {
              extractDynamicUrls(
                entryLabel,
                v,
                isLive: isLive,
                depth: depth + 1,
              );
            }
          }
        }
      }
    }

    void extractSingleLiveCamera(String cameraLabel, dynamic camNode) {
      if (camNode == null) return;
      if (camNode is String) {
        extractDynamicUrls(cameraLabel, camNode, isLive: true);
        return;
      }
      if (camNode is Map) {
        // 智云 get-sub-info 直播节点中 m3u8 的 auth_key 实时有效（约4小时），而同节点下 flv/rtmp 的 key 为陈旧值；
        // 当存在有效 m3u8/stream_m3u8 时只提取 HLS 流，避免陈旧 flv 干扰切换。
        final freshHls =
            (camNode['m3u8'] ??
                    camNode['stream_m3u8'] ??
                    camNode['hls_url'] ??
                    camNode['hls'])
                ?.toString()
                .trim();
        if (freshHls != null && freshHls.isNotEmpty) {
          extractDynamicUrls(cameraLabel, freshHls, isLive: true);
          return;
        }
      }
      extractDynamicUrls(cameraLabel, camNode, isLive: true);
    }

    void extractLiveNode(String label, dynamic node) {
      if (node == null) return;
      if (node is Map) {
        // 含有机位子结构（output / output_student / output_ppt 等）时，仅提取真实视频机位，跳过纯语音合成通道 output_tts
        bool handledCameraMap = false;
        if (node.containsKey('output')) {
          extractSingleLiveCamera('教师画面', node['output']);
          handledCameraMap = true;
        }
        if (node.containsKey('output_ppt')) {
          extractSingleLiveCamera('课件画面', node['output_ppt']);
          handledCameraMap = true;
        }
        if (node.containsKey('output_student')) {
          extractSingleLiveCamera('学生画面', node['output_student']);
          handledCameraMap = true;
        }
        if (node.containsKey('teacher')) {
          extractSingleLiveCamera('教师画面', node['teacher']);
          handledCameraMap = true;
        }
        if (node.containsKey('ppt')) {
          extractSingleLiveCamera('课件画面', node['ppt']);
          handledCameraMap = true;
        }
        if (node.containsKey('student')) {
          extractSingleLiveCamera('学生画面', node['student']);
          handledCameraMap = true;
        }
        if (handledCameraMap) return;
        extractSingleLiveCamera(label, node);
        return;
      }
      extractDynamicUrls(label, node, isLive: true);
    }

    void extractFromMap(Map? container, {String prefix = ''}) {
      if (container == null) return;

      extractDynamicUrls('${prefix}课堂回放', container['playurl'], isLive: false);
      extractDynamicUrls('${prefix}回放视频', container['play_url'], isLive: false);
      extractDynamicUrls('${prefix}视频流', container['video_url'], isLive: false);
      extractDynamicUrls(
        '${prefix}视频列表',
        container['video_list'],
        isLive: false,
      );
      extractDynamicUrls('${prefix}点播列表', container['vod_list'], isLive: false);

      final savePlayback = container['save_playback'];
      if (savePlayback is Map) {
        final isMpc = savePlayback['is_mpc']?.toString() == '1';
        if (isMpc && savePlayback['mpc'] != null) {
          extractDynamicUrls(
            '${prefix}多视角回放',
            savePlayback['mpc'],
            isLive: false,
          );
        }
        if (savePlayback['pgc'] != null) {
          extractDynamicUrls(
            '${prefix}导播回放',
            savePlayback['pgc'],
            isLive: false,
          );
        }
        if (savePlayback['play_addres_arr'] != null) {
          extractDynamicUrls(
            '${prefix}标准回放',
            savePlayback['play_addres_arr'],
            isLive: false,
          );
        }
        if (savePlayback['contents'] != null) {
          extractDynamicUrls(
            '${prefix}标准回放',
            savePlayback['contents'],
            isLive: false,
          );
        }
      } else if (savePlayback != null) {
        extractDynamicUrls('${prefix}标准回放', savePlayback, isLive: false);
      }

      final relationData = container['relation_data'];
      if (relationData is Map) {
        extractDynamicUrls(
          '${prefix}关联回放',
          relationData['path'] ?? relationData['url'],
          isLive: false,
        );
      }

      final playback = container['playback'];
      if (playback != null) {
        extractDynamicUrls('${prefix}课堂回放主视角', playback, isLive: false);
      }

      final fileList = container['file_list'];
      if (fileList != null) {
        extractDynamicUrls('${prefix}回放视角', fileList, isLive: false);
      }
    }

    try {
      var token = await ensureValidToken();
      bool refreshedAuthOnce = false;

      Future<Map<String, dynamic>?> fetchAuthedJson(Uri uri) async {
        Future<(int, String)> doGet(String? tk) async {
          final req = await client.getUrl(uri);
          req.followRedirects = false;
          req.headers.set('Accept', 'application/json');
          if (tk != null && tk.isNotEmpty) {
            req.headers.set('Authorization', 'Bearer $tk');
            req.headers.set('Cookie', buildZhiyunCookieHeader(tk));
          }
          req.headers.set('Origin', 'https://classroom.zju.edu.cn');
          req.headers.set('Referer', 'https://classroom.zju.edu.cn/');
          req.headers.set(
            'User-Agent',
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36',
          );
          final resp = await req.close().timeout(const Duration(seconds: 7));
          _syncServerClockFromResponse(resp);
          final body = await resp.transform(utf8.decoder).join();
          return (resp.statusCode, body);
        }

        var (status, body) = await doGet(token);
        var trimmed = body.trimLeft();
        bool expired =
            status == 401 ||
            status == 403 ||
            status == 301 ||
            status == 302 ||
            trimmed.startsWith('<');
        dynamic decoded;
        if (!expired && status == 200 && trimmed.isNotEmpty) {
          try {
            decoded = jsonDecode(body);
            if (decoded is Map) {
              final cStr = decoded['code']?.toString() ?? '';
              final mStr = (decoded['msg'] ?? decoded['message'] ?? '')
                  .toString()
                  .toLowerCase();
              if (cStr == '401' ||
                  cStr == '403' ||
                  cStr == '-401' ||
                  mStr.contains('登录') ||
                  mStr.contains('认证') ||
                  mStr.contains('unauthorized')) {
                expired = true;
              }
            }
          } catch (_) {}
        }
        if (expired && !refreshedAuthOnce) {
          refreshedAuthOnce = true;
          token = await ensureValidToken(forceRefresh: true);
          (status, body) = await doGet(token);
          trimmed = body.trimLeft();
          if (status == 200 && trimmed.isNotEmpty && !trimmed.startsWith('<')) {
            try {
              decoded = jsonDecode(body);
            } catch (_) {
              decoded = null;
            }
          } else {
            decoded = null;
          }
        }
        if (decoded is Map<String, dynamic>) return decoded;
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
        return null;
      }

      var resolvedSubId = subId.trim();
      if (resolvedSubId == courseId) {
        resolvedSubId = '';
      }
      if (resolvedSubId.isEmpty) {
        final todayActive = await fetchActiveSubIdForDate(
          courseId,
          DateTime.now(),
          bypassCache: preferLive,
        );
        if (todayActive != null &&
            todayActive.isNotEmpty &&
            todayActive != courseId) {
          resolvedSubId = todayActive;
        }
      }

      bool subIsLive = false;
      bool subIsEndedOrReplay = false;
      final deferredStreamIdCandidates = <({String label, String streamId})>[];

      void inspectSubItemMap(
        Map<String, dynamic> data, {
        String prefix = '',
        bool allowLiveUrls = true,
      }) {
        if (checkIsLive(item: data)) {
          subIsLive = true;
          if (resolvedSubId.isNotEmpty && resolvedSubId != courseId) {
            _liveSubItemCache['${courseId}_$resolvedSubId'] = {
              ...?_liveSubItemCache['${courseId}_$resolvedSubId'],
              ...data,
              'sub_id': resolvedSubId,
              'is_live': true,
            };
          }
        }
        final statusStr =
            (data['sub_status'] ?? data['status'])?.toString() ?? '';
        final statusLabel = data['status_label']?.toString() ?? '';
        if (statusStr == '3' ||
            statusStr == '4' ||
            statusStr == '6' ||
            statusLabel.contains('回放') ||
            statusLabel.contains('已结束')) {
          subIsEndedOrReplay = true;
        }

        extractFromMap(data, prefix: prefix);

        for (final contentField in ['content', 'sub_content', 'room_data']) {
          final rawContent = data[contentField];
          Map? contentMap;
          if (rawContent is String && rawContent.trim().startsWith('{')) {
            try {
              contentMap = jsonDecode(rawContent) as Map?;
            } catch (_) {}
          } else if (rawContent is Map) {
            contentMap = rawContent;
          }
          if (contentMap != null) {
            extractFromMap(contentMap, prefix: prefix);
            if (allowLiveUrls) {
              extractLiveNode('${prefix}实时直播', contentMap['live_url']);
              for (final val in contentMap.values) {
                if (val is Map) {
                  final sidVal = val['stream_id']?.toString().trim() ?? '';
                  if (sidVal.isNotEmpty) {
                    final sName = val['stream_name']?.toString().trim() ?? '';
                    final sLabel = sName.isNotEmpty ? sName : '课堂实时直播';
                    deferredStreamIdCandidates.add((
                      label: sLabel,
                      streamId: sidVal,
                    ));
                  }
                }
              }
            }
          }
        }

        if (allowLiveUrls) {
          extractLiveNode('${prefix}实时直播', data['live_url']);
          extractLiveNode('${prefix}直播流', data['stream_url']);
          extractLiveNode('${prefix}HLS 直播流', data['hls_url']);
        }
      }

      // 1. 优先查询 yjapi get-sub-info（标准 Bearer 鉴权，直接返回有效 4 小时的 livepgc m3u8 直播流）
      if (resolvedSubId.isNotEmpty) {
        final subInfoUris = [
          Uri.parse(
            'https://yjapi.cmc.zju.edu.cn/courseapi/v3/portal-home-setting/get-sub-info?course_id=$courseId&sub_id=$resolvedSubId',
          ),
          Uri.parse(
            '$_kZhiyunBaseUrl/courseapi/v3/portal-home-setting/get-sub-info?course_id=$courseId&sub_id=$resolvedSubId',
          ),
          Uri.parse(
            'https://yjapi.cmc.zju.edu.cn/courseapi/v2/course-live/search-live-course-list?all=1&course_id=$courseId&sub_id=$resolvedSubId&need_time_quantum=1&unique_course=1&with_sub_duration=1&with_sub_data=1&with_room_data=1&show_all=1&show_delete=2',
          ),
          Uri.parse(
            'https://yjapi.cmc.zju.edu.cn/courseapi/v2/course-live/get-sub-info?course_id=$courseId&sub_id=$resolvedSubId',
          ),
        ];

        for (final subInfoUri in subInfoUris) {
          try {
            final decoded = await fetchAuthedJson(subInfoUri);
            if (decoded == null) continue;

            final rawData = decoded['data'] ?? decoded['result'];
            if (rawData is Map) {
              if (rawData['data'] is Map) {
                inspectSubItemMap(
                  _normalizeCatalogueItem(rawData['data'] as Map),
                );
              } else {
                inspectSubItemMap(_normalizeCatalogueItem(rawData));
              }
            }
            for (final item in _extractSubItemsFromResponse(decoded)) {
              final sid = item['sub_id']?.toString() ?? '';
              if (sid.isEmpty || sid == resolvedSubId) {
                inspectSubItemMap(item);
              }
            }

            if (preferLive || subIsLive) {
              if (liveStreams.isNotEmpty) break;
            } else if (replayStreams.isNotEmpty) {
              break;
            }
          } catch (_) {}
        }
      }

      // 2. 直播流接口 getscreenstream（ilive 互动/双流课次由该接口返回 type=3 教师 / type=2 课件 / type=4 学生 的 stream_m3u8）
      if (resolvedSubId.isNotEmpty &&
          (preferLive ||
              subIsLive ||
              (replayStreams.isEmpty && !subIsEndedOrReplay))) {
        final screenUris = [
          Uri.parse(
            'https://yjapi.cmc.zju.edu.cn/courseapi/index.php/v2/meta/getscreenstream?sub_id=$resolvedSubId',
          ),
          Uri.parse(
            '$_kZhiyunBaseUrl/courseapi/index.php/v2/meta/getscreenstream?sub_id=$resolvedSubId',
          ),
          Uri.parse(
            'https://yjapi.cmc.zju.edu.cn/courseapi/v2/Room/getscreenstream?sub_id=$resolvedSubId',
          ),
          Uri.parse(
            '$_kZhiyunBaseUrl/courseapi/v2/Room/getscreenstream?sub_id=$resolvedSubId',
          ),
        ];
        for (final screenUri in screenUris) {
          try {
            final beforeScreenCount = liveStreams.length;
            final screenJson = await fetchAuthedJson(screenUri);
            if (screenJson == null) continue;
            final dynamic dataList =
                (screenJson['result'] is Map
                    ? screenJson['result']['data']
                    : null) ??
                (screenJson['data'] is Map
                    ? screenJson['data']['data'] ?? screenJson['data']['list']
                    : screenJson['data']) ??
                screenJson['list'];
            if (dataList is List) {
              for (final item in dataList) {
                if (item is Map) {
                  final type = item['type']?.toString() ?? '';
                  final rawName = item['stream_name']?.toString().trim() ?? '';
                  final label = type == '2'
                      ? '课件画面'
                      : type == '3'
                      ? '教师画面'
                      : type == '4'
                      ? '学生画面'
                      : (rawName.isNotEmpty ? rawName : '课堂实时直播');
                  extractLiveNode(label, item);
                }
              }
            } else if (dataList is Map) {
              extractLiveNode('课堂实时直播', dataList);
            }
            if (liveStreams.length > beforeScreenCount) break;
          } catch (_) {}
        }
      }

      // 若 live_url 与 getscreenstream 均未返回，但 content 中给出了 stream_id，构造标准 livepgc HLS 地址兜底
      if (liveStreams.isEmpty && deferredStreamIdCandidates.isNotEmpty) {
        for (final c in deferredStreamIdCandidates) {
          addStream(
            c.label,
            'https://livepgc.cmc.zju.edu.cn/pgc/${c.streamId}.m3u8',
            isLive: true,
          );
        }
      }

      // 3. 从课程目录补充提取回放视频直链（严禁从离线目录缓存提取 live_url，避免混入已过期的 auth_key）
      if (!preferLive || (liveStreams.isEmpty && replayStreams.isEmpty)) {
        final catList = await fetchCourseCatalogue(courseId);
        for (final item in catList) {
          final itemSubId = item['sub_id']?.toString() ?? '';
          if (resolvedSubId.isNotEmpty && itemSubId != resolvedSubId) continue;
          inspectSubItemMap(item, prefix: '目录', allowLiveUrls: false);
        }
      }

      // 4. 对未返回真实 .m3u8 的 HTTP-FLV 直播流补充派生 HLS 候选（重新计算路径签名 t）
      for (final item in deferredFlvToHls) {
        var hlsCandidate = item.flvUrl.replaceFirst(
          RegExp(r'\.flv(\?|$)', caseSensitive: false),
          r'.m3u8$1',
        );
        final hlsKey = getCanonicalStreamKey(hlsCandidate);
        if (!seenCanonicalUrls.add(hlsKey)) continue;
        bool hasOpenSign = false;
        try {
          final parsed = Uri.parse(hlsCandidate);
          final qp = Map<String, String>.from(parsed.queryParameters);
          hasOpenSign = qp.containsKey('pt') && qp.containsKey('sig');
          // 移除针对 .flv 路径生成的旧 t 签名，令 signPlayUrl 按 .m3u8 路径重签
          qp.remove('t');
          hlsCandidate = parsed.replace(queryParameters: qp).toString();
        } catch (_) {}
        var signedHls = signPlayUrl(hlsCandidate, isLive: true);
        signedHls = appendTokenToUrl(signedHls, null);
        if (seenUrls.add(signedHls)) {
          if (hasOpenSign) {
            openSignSynthesizedUrls.add(signedHls);
          }
          final hlsLabel = item.label.contains('(FLV)')
              ? item.label.replaceAll('(FLV)', '(HLS)')
              : '${item.label} (HLS)';
          liveStreams.add(
            ZhiyunStreamOption(label: hlsLabel, url: signedHls, isLive: true),
          );
        }
      }

      int effectivePriority(ZhiyunStreamOption opt) {
        if (openSignSynthesizedUrls.contains(opt.url)) {
          // 携带 .flv 原始 pt/sig 派生的 .m3u8 排在真实签名 .flv 之后作兜底，避免无效签名引发超时等待
          return opt.url.toLowerCase().startsWith('https://') ? 105 : 5;
        }
        return _streamPriority(opt);
      }

      List<ZhiyunStreamOption> disambiguateStreams(
        List<ZhiyunStreamOption> list,
      ) {
        final labelCounts = <String, int>{};
        for (final opt in list) {
          labelCounts[opt.label] = (labelCounts[opt.label] ?? 0) + 1;
        }
        final labelIndices = <String, int>{};
        final result = <ZhiyunStreamOption>[];
        for (final opt in list) {
          if ((labelCounts[opt.label] ?? 0) > 1) {
            final idx = (labelIndices[opt.label] ?? 0) + 1;
            labelIndices[opt.label] = idx;
            var formatSuffix = '';
            final u = opt.url.toLowerCase();
            if (u.contains('.m3u8')) {
              formatSuffix = ' (HLS)';
            } else if (u.contains('.mp4')) {
              formatSuffix = ' (MP4)';
            } else if (u.contains('.flv')) {
              formatSuffix = ' (FLV)';
            }
            final newLabel =
                formatSuffix.isNotEmpty &&
                    !opt.label.contains(formatSuffix.trim())
                ? '${opt.label}$formatSuffix'
                : '${opt.label} $idx';
            result.add(
              ZhiyunStreamOption(
                label: newLabel,
                url: opt.url,
                isLive: opt.isLive,
              ),
            );
          } else {
            result.add(opt);
          }
        }
        return result;
      }

      liveStreams.sort(
        (a, b) => effectivePriority(b).compareTo(effectivePriority(a)),
      );
      replayStreams.sort(
        (a, b) => _streamPriority(b).compareTo(_streamPriority(a)),
      );

      final finalLive = disambiguateStreams(liveStreams);
      final finalReplay = disambiguateStreams(replayStreams);

      // 直播模式/正在直播时优先直播流；回放模式优先回放流
      if (preferLive || subIsLive) {
        return [...finalLive, ...finalReplay];
      }
      if (finalReplay.isNotEmpty) {
        // 如果已明确生成回放或课已结束，不再把失效的直播 URL 放在可选列表里干扰播放
        return finalReplay;
      }
      return finalLive;
    } catch (e) {
      debugPrint('[ZhiyunService] fetchLessonStreams error: $e');
      return const [];
    } finally {
      client.close(force: true);
    }
  }

  /// 获取智云课堂单节课的 PPT 幻灯片截图列表（按时间轴排序）
  static Future<List<ZhiyunPptSlide>> fetchLessonPptSlides({
    required String courseId,
    required String subId,
    bool throwOnError = false,
  }) async {
    final client = createHttpClient();
    final slides = <ZhiyunPptSlide>[];
    final seenUrls = <String>{};

    try {
      var token = await ensureValidToken();

      Future<HttpClientResponse> requestPage(int page, String? tk) async {
        final uri = Uri.parse(
          '$_kZhiyunBaseUrl/pptnote/v1/schedule/search-ppt?course_id=$courseId&sub_id=$subId&page=$page&per_page=100',
        );
        final req = await client.getUrl(uri);
        req.followRedirects = false;
        _applyZhiyunApiHeaders(req, tk);
        return req.close().timeout(const Duration(seconds: 8));
      }

      for (var page = 1; page <= 5; page++) {
        var resp = await requestPage(page, token);
        if (resp.statusCode == 401 || resp.statusCode == 403) {
          await resp.drain();
          token = await ensureValidToken(forceRefresh: true);
          resp = await requestPage(page, token);
        }
        if (resp.statusCode != 200) {
          final statusCode = resp.statusCode;
          await resp.drain();
          if (throwOnError && page == 1) {
            throw HttpException('HTTP $statusCode');
          }
          break;
        }
        final body = await resp.transform(utf8.decoder).join();
        final decoded = jsonDecode(body);
        var pageCount = 0;
        if (decoded is Map) {
          final list =
              decoded['list'] ??
              (decoded['data'] is Map ? decoded['data']['list'] : null);
          if (list is List) {
            pageCount = list.length;
            for (final item in list) {
              if (item is! Map) continue;
              final sec =
                  int.tryParse(item['created_sec']?.toString() ?? '0') ?? 0;
              var imgUrl = item['pptimgurl']?.toString() ?? '';
              final contentRaw = item['content'];
              if (imgUrl.isEmpty && contentRaw is String) {
                try {
                  final cMap = jsonDecode(contentRaw);
                  if (cMap is Map) {
                    imgUrl = cMap['pptimgurl']?.toString() ?? '';
                  }
                } catch (_) {}
              } else if (imgUrl.isEmpty && contentRaw is Map) {
                imgUrl = contentRaw['pptimgurl']?.toString() ?? '';
              }
              if (imgUrl.isNotEmpty && seenUrls.add(imgUrl)) {
                slides.add(ZhiyunPptSlide(imageUrl: imgUrl, createdSec: sec));
              }
            }
          }
        }
        if (pageCount < 100) break;
      }
    } catch (e) {
      debugPrint('[ZhiyunService] fetchLessonPptSlides error: $e');
      if (throwOnError) rethrow;
    } finally {
      client.close(force: true);
    }

    return slides;
  }

  /// 获取智云课堂单节课的语音转写字幕列表
  static Future<List<ZhiyunTranscriptSegment>> fetchLessonTranscript({
    required String subId,
    bool throwOnError = false,
  }) async {
    final client = createHttpClient();
    final segments = <ZhiyunTranscriptSegment>[];

    try {
      var token = await ensureValidToken();
      final uri = Uri.parse(
        '$_kZhiyunApiBaseUrl/courseapi/v3/web-socket/search-trans-result?sub_id=$subId&format=json',
      );

      Future<HttpClientResponse> sendReq(String? tk) async {
        final req = await client.getUrl(uri);
        req.followRedirects = false;
        _applyZhiyunApiHeaders(req, tk);
        return req.close().timeout(const Duration(seconds: 8));
      }

      var resp = await sendReq(token);
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        await resp.drain();
        token = await ensureValidToken(forceRefresh: true);
        resp = await sendReq(token);
      }
      if (resp.statusCode != 200) {
        final statusCode = resp.statusCode;
        await resp.drain();
        if (throwOnError) {
          throw HttpException('HTTP $statusCode');
        }
        return segments;
      }
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final list = decoded['list'];
        if (list is List && list.isNotEmpty) {
          for (final entry in list) {
            if (entry is Map && entry['all_content'] is List) {
              for (final seg in entry['all_content'] as List) {
                if (seg is! Map) continue;
                final text = seg['Text']?.toString().trim() ?? '';
                if (text.isEmpty) continue;
                final begin =
                    int.tryParse(seg['BeginSec']?.toString() ?? '0') ?? 0;
                final end = int.tryParse(seg['EndSec']?.toString() ?? '0') ?? 0;
                segments.add(
                  ZhiyunTranscriptSegment(
                    beginSec: begin,
                    endSec: end,
                    text: text,
                  ),
                );
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('[ZhiyunService] fetchLessonTranscript error: $e');
      if (throwOnError) rethrow;
    } finally {
      client.close(force: true);
    }

    return segments;
  }

  /// 从智云课堂目录接口提取教师上传的共享课件直链列表
  static Future<List<Map<String, String>>> fetchZhiyunCourseware(
    String courseId,
  ) async {
    final client = createHttpClient();
    final files = <Map<String, String>>[];
    final seenUrls = <String>{};

    try {
      var token = await ensureValidToken();
      var refreshedOnce = false;
      for (final base in const [_kZhiyunApiBaseUrl, _kZhiyunBaseUrl]) {
        final uri = Uri.parse(
          '$base/courseapi/v2/course/catalogue?course_id=$courseId',
        );
        Future<(int, String)> doGet(String? tk) async {
          final req = await client.getUrl(uri);
          req.followRedirects = false;
          _applyZhiyunApiHeaders(req, tk);
          final resp = await req.close().timeout(const Duration(seconds: 8));
          _syncServerClockFromResponse(resp);
          final body = await resp.transform(utf8.decoder).join();
          return (resp.statusCode, body);
        }

        var (status, body) = await doGet(token);
        if (_isAuthErrorResponse(status, body) && !refreshedOnce) {
          refreshedOnce = true;
          token = await ensureValidToken(forceRefresh: true);
          if (token != null && token.isNotEmpty) {
            (status, body) = await doGet(token);
          }
        }
        if (status != 200 || _isAuthErrorResponse(status, body)) continue;
        final decoded = jsonDecode(body);
        if (decoded is Map && decoded['result'] is Map) {
          final dataList = decoded['result']['data'];
          if (dataList is List) {
            for (final item in dataList) {
              if (item is! Map) continue;
              final lessonTitle = item['title']?.toString() ?? '智云课件';
              final rawContent = item['content'];
              Map? contentMap;
              if (rawContent is String && rawContent.trim().startsWith('{')) {
                try {
                  contentMap = jsonDecode(rawContent) as Map?;
                } catch (_) {}
              } else if (rawContent is Map) {
                contentMap = rawContent;
              }
              final downloadMap = contentMap?['download'];
              if (downloadMap is Map) {
                downloadMap.forEach((_, val) {
                  if (val is Map) {
                    final name = val['file_name']?.toString() ?? '';
                    final url = val['url']?.toString() ?? '';
                    if (name.isNotEmpty &&
                        url.startsWith('http') &&
                        seenUrls.add(url)) {
                      files.add({
                        'name': name,
                        'url': url,
                        'sectionTitle': lessonTitle,
                      });
                    }
                  }
                });
              }
            }
          }
          break;
        }
      }
    } catch (e) {
      debugPrint('[ZhiyunService] fetchZhiyunCourseware error: $e');
    } finally {
      client.close(force: true);
    }

    return files;
  }
}

class ZhiyunStreamOption {
  final String label;
  final String url;
  final bool isLive;

  const ZhiyunStreamOption({
    required this.label,
    required this.url,
    this.isLive = false,
  });
}

class ZhiyunPptSlide {
  final String imageUrl;
  final int createdSec;

  const ZhiyunPptSlide({required this.imageUrl, required this.createdSec});

  String get timeLabel {
    final m = (createdSec ~/ 60).toString().padLeft(2, '0');
    final s = (createdSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

class ZhiyunTranscriptSegment {
  final int beginSec;
  final int endSec;
  final String text;

  const ZhiyunTranscriptSegment({
    required this.beginSec,
    required this.endSec,
    required this.text,
  });

  String get timeLabel {
    final m = (beginSec ~/ 60).toString().padLeft(2, '0');
    final s = (beginSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}
