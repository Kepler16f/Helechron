// This implementation is adapted from the project "login-ZJU" by 5dbwat4(https://github.com/5dbwat4/login-ZJU) under the MIT License.
// See: https://github.com/5dbwat4/login-ZJU/blob/main/src/utils/fetch-with-cookie.ts

import 'dart:convert';
import 'dart:io';

import 'package:celechron/database/database_helper.dart';
import 'package:celechron/http/data_source_status.dart';
import 'package:celechron/http/zjuServices/exceptions.dart';
import 'package:celechron/services/diagnostic_log_service.dart';
import 'package:celechron/services/todo_task_sync.dart';
import 'package:celechron/services/zhiyun_service.dart';
import 'package:celechron/utils/tuple.dart';
import 'package:celechron/model/todo.dart';
import 'package:flutter/foundation.dart';
import 'package:celechron/http/zjuServices/zjuam.dart';
import 'package:celechron/services/secure_storage_service.dart';
import 'package:hive/hive.dart';
import 'response_utils.dart';

@visibleForTesting
Uri? coursesMetaRefreshTarget(String body, Uri source) {
  final metaTags = RegExp(r'<meta\b[^>]*>', caseSensitive: false)
      .allMatches(body)
      .map((match) => match.group(0) ?? '');
  final refreshAttribute =
      RegExp(r'''http-equiv\s*=\s*["']?refresh''', caseSensitive: false);
  final urlAttribute =
      RegExp(r'''url\s*=\s*["']?([^"' >;]+)''', caseSensitive: false);
  for (final tag in metaTags) {
    if (!refreshAttribute.hasMatch(tag)) continue;
    final rawTarget = urlAttribute.firstMatch(tag)?.group(1);
    if (rawTarget == null || rawTarget.isEmpty) continue;
    final target = source.resolve(rawTarget.replaceAll('&amp;', '&'));
    final targetHost = target.host.toLowerCase();
    final isZjuHost =
        targetHost == 'zju.edu.cn' || targetHost.endsWith('.zju.edu.cn');
    if (target.scheme == 'https' && isZjuHost) return target;
  }
  return null;
}

/// 学在浙大客户端；手动跟随 SSO 跳转并维护业务 SESSION，失败时回退作业缓存。
class Courses {
  static final Uri _todoUri = Uri.parse("https://courses.zju.edu.cn/api/todos");

  static Cookie? _cachedStaticSession;
  static Cookie? get cachedSession =>
      _cachedStaticSession ?? _readPersistedSessionCookie();

  @visibleForTesting
  static void setCachedSessionForTesting(Cookie? cookie) {
    _cachedStaticSession = cookie;
  }

  /// 最近一次附件上传或作业提交失败的可读诊断原因
  static String? lastUploadError;
  static String? lastSubmitError;

  static void _persistSessionCookie(Cookie cookie) {
    _cachedStaticSession = cookie;
    try {
      if (Hive.isBoxOpen('dbOptions')) {
        final box = Hive.box('dbOptions');
        box.put('courses_session_name', cookie.name);
        box.put('courses_session_value', cookie.value);
        box.put(
            'courses_session_domain', cookie.domain ?? 'courses.zju.edu.cn');
        box.put('courses_session_path', cookie.path ?? '/');
      }
    } catch (_) {}
  }

  static Cookie? _readPersistedSessionCookie() {
    try {
      if (Hive.isBoxOpen('dbOptions')) {
        final box = Hive.box('dbOptions');
        final name = box.get('courses_session_name')?.toString();
        final val = box.get('courses_session_value')?.toString();
        if (name != null && val != null && val.isNotEmpty) {
          final cookie = Cookie(name, val)
            ..domain = box.get('courses_session_domain')?.toString() ??
                'courses.zju.edu.cn'
            ..path = box.get('courses_session_path')?.toString() ?? '/';
          _cachedStaticSession = cookie;
          return cookie;
        }
      }
    } catch (_) {}
    return null;
  }

  /// 查询指定课程的用户活动阅读与完成情况（用于探测作业提交与打分状态）
  static Future<Map<String, dynamic>?> fetchActivityReadsForCourse(
    HttpClient httpClient,
    String courseId, {
    Cookie? sessionCookie,
  }) async {
    if (courseId.isEmpty) return null;
    var session = sessionCookie ?? cachedSession;
    session ??= await ensureSession(httpClient);
    if (session == null) return null;

    final uri = Uri.parse(
        'https://courses.zju.edu.cn/api/course/$courseId/activity-reads-for-user');
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final request = await httpClient.getUrl(uri).timeout(
              const Duration(seconds: 8),
              onTimeout: () => throw requestTimeout(),
            );
        request.followRedirects = false;
        request.cookies.add(session!);
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');

        final response = await request.close().timeout(
              const Duration(seconds: 8),
              onTimeout: () => throw requestTimeout(),
            );
        if (response.statusCode == HttpStatus.ok) {
          final body = await readResponseBody(
            response,
            context: '学在浙大作业提交状态接口',
          );
          if (looksLikeHtml(body)) {
            if (attempt == 0) {
              final refreshed =
                  await ensureSession(httpClient, forceRefresh: true);
              if (refreshed != null) {
                session = refreshed;
                continue;
              }
            }
            return null;
          }
          return decodeJsonMap(body, context: '学在浙大作业提交状态');
        }
        await response.drain<void>();
        if (attempt == 0 &&
            (response.statusCode == HttpStatus.unauthorized ||
                isHttpRedirectStatus(response.statusCode))) {
          final refreshed =
              await ensureSession(httpClient, forceRefresh: true);
          if (refreshed != null) {
            session = refreshed;
            continue;
          }
        }
        return null;
      } catch (e) {
        debugPrint('fetchActivityReadsForCourse error: $e');
        return null;
      }
    }
    return null;
  }

  static String? sanitizeDownloadFileName(String raw) {
    final cleaned = raw
        .trim()
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_')
        .trim();
    if (cleaned.isEmpty) return null;
    if (cleaned.runes.length <= 140) return cleaned;
    final dotIdx = cleaned.lastIndexOf('.');
    if (dotIdx > 0 && dotIdx < cleaned.length - 1) {
      final ext = cleaned.substring(dotIdx);
      final maxStem = 140 - ext.runes.length;
      if (maxStem > 16) {
        final stem = String.fromCharCodes(cleaned.runes.take(maxStem));
        return '$stem$ext';
      }
    }
    return String.fromCharCodes(cleaned.runes.take(140));
  }

  static Uri _upgradeZjuHttps(Uri uri) {
    final host = uri.host.toLowerCase();
    if (uri.scheme == 'http' &&
        (host == 'zju.edu.cn' || host.endsWith('.zju.edu.cn'))) {
      return uri.replace(scheme: 'https');
    }
    return uri;
  }

  static void _clearCachedSession() {
    _cachedStaticSession = null;
    try {
      if (Hive.isBoxOpen('dbOptions')) {
        final box = Hive.box('dbOptions');
        box.delete('courses_session_name');
        box.delete('courses_session_value');
        box.delete('courses_session_domain');
        box.delete('courses_session_path');
      }
    } catch (_) {}
  }

  /// 确保获取到有效的学在浙大业务 session Cookie；当 [forceRefresh] 为 true 时清除旧缓存并用统一身份认证重登
  static Future<Cookie?> ensureSession(
    HttpClient httpClient, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      final existing = cachedSession;
      if (existing != null) return existing;
    } else {
      _clearCachedSession();
    }
    try {
      const secureStorage = FlutterSecureStorage();
      final username = await secureStorage.read(key: 'username');
      final password = await secureStorage.read(key: 'password');
      if (username != null &&
          password != null &&
          username.isNotEmpty &&
          password.isNotEmpty) {
        final ssoCookie =
            await ZjuAm.getSsoCookie(httpClient, username, password);
        if (ssoCookie != null) {
          final courses = Courses();
          await courses.login(httpClient, ssoCookie);
          return cachedSession;
        }
      }
    } catch (e) {
      debugPrint('Courses.ensureSession error: $e');
    }
    return cachedSession;
  }

  /// 从各种不同结构/字段的活动详情 JSON 中提取作业说明与要求文本或 HTML
  static String extractDescription(Map<String, dynamic>? details) {
    if (details == null) return '';
    final candidates = [
      details['description'],
      details['content'],
      details['instructions'],
      details['instruction'],
      details['body'],
      details['requirement'],
      details['requirements'],
      details['note'],
      details['intro'],
      details['text'],
      if (details['homework'] is Map) ...[
        (details['homework'] as Map)['description'],
        (details['homework'] as Map)['content'],
        (details['homework'] as Map)['instructions'],
        (details['homework'] as Map)['requirement'],
      ],
      if (details['activity'] is Map) ...[
        (details['activity'] as Map)['description'],
        (details['activity'] as Map)['content'],
        (details['activity'] as Map)['instructions'],
      ],
      if (details['data'] is Map) ...[
        (details['data'] as Map)['description'],
        (details['data'] as Map)['content'],
        (details['data'] as Map)['instruction'],
        (details['data'] as Map)['instructions'],
      ],
    ];
    for (final c in candidates) {
      if (c != null && c.toString().trim().isNotEmpty) {
        return c.toString().trim();
      }
    }
    return '';
  }

  /// 从各种活动结构中提取教师附件列表
  static List<Map<String, dynamic>> extractUploads(
      Map<String, dynamic>? details) {
    if (details == null) return [];
    final candidates = [
      details['uploads'],
      details['attachments'],
      details['files'],
      details['reference_materials'],
      if (details['homework'] is Map) (details['homework'] as Map)['uploads'],
      if (details['activity'] is Map) (details['activity'] as Map)['uploads'],
      if (details['data'] is Map) (details['data'] as Map)['uploads'],
    ];
    for (final c in candidates) {
      if (c is List && c.isNotEmpty) {
        return c
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    }
    return [];
  }

  /// 查询指定课程活动详情（作业标题、富文本/HTML 说明要求、截止时间、附件等）
  /// 兼容 TronClass 多租户路由：优先请求课程特定作业路由，回退通用活动路由，合并说明与附件
  static Future<Map<String, dynamic>?> fetchActivityDetails(
    HttpClient httpClient,
    String activityId, {
    String? courseId,
    Cookie? sessionCookie,
  }) async {
    if (activityId.isEmpty) return null;
    var session = sessionCookie ?? cachedSession;
    if (session == null) {
      session = await ensureSession(httpClient);
      if (session == null) return null;
    }

    final candidateUris = <Uri>[];
    if (courseId != null && courseId.isNotEmpty) {
      candidateUris.add(Uri.parse(
          'https://courses.zju.edu.cn/api/courses/$courseId/homework-activities/$activityId'));
      candidateUris.add(Uri.parse(
          'https://courses.zju.edu.cn/api/course/$courseId/homework-activities/$activityId'));
      candidateUris.add(Uri.parse(
          'https://courses.zju.edu.cn/api/courses/$courseId/activities/$activityId'));
      candidateUris.add(Uri.parse(
          'https://courses.zju.edu.cn/api/course/activities/$activityId'));
    }
    candidateUris.add(
        Uri.parse('https://courses.zju.edu.cn/api/activities/$activityId'));

    Map<String, dynamic>? bestResult;
    var sessionRefreshed = false;

    for (var i = 0; i < candidateUris.length; i++) {
      final uri = candidateUris[i];
      try {
        final request = await httpClient.getUrl(uri).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        request.followRedirects = false;
        if (session != null) {
          request.cookies.add(session);
        }
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');

        final response = await request.close().timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );

        if (response.statusCode == HttpStatus.ok) {
          final body = await readResponseBody(
            response,
            context: '学在浙大作业详情接口(${uri.path})',
          );
          if (looksLikeHtml(body)) {
            if (!sessionRefreshed) {
              sessionRefreshed = true;
              final refreshed =
                  await ensureSession(httpClient, forceRefresh: true);
              if (refreshed != null) {
                session = refreshed;
                i--;
                continue;
              }
            }
            continue;
          }
          final json = decodeJsonMap(body, context: '学在浙大作业详情');
          if (json.isNotEmpty) {
            if (bestResult == null) {
              bestResult = Map<String, dynamic>.from(json);
            } else {
              // 深度补充字段，避免旧路由缺少说明或附件
              final target = bestResult;
              json.forEach((k, v) {
                if (v != null) {
                  final existing = target[k];
                  if (existing == null ||
                      (existing is String && existing.isEmpty) ||
                      (existing is List &&
                          existing.isEmpty &&
                          v is List &&
                          v.isNotEmpty)) {
                    target[k] = v;
                  }
                }
              });
            }

            // 若已解析出有效作业说明文本/HTML，则说明已命中最佳详情，结束后续探测
            final desc = extractDescription(bestResult);
            if (desc.isNotEmpty) {
              break;
            }
          }
        } else {
          await response.drain<void>();
          if (!sessionRefreshed &&
              (response.statusCode == HttpStatus.unauthorized ||
                  isHttpRedirectStatus(response.statusCode))) {
            // 缓存会话过期，强制通过统一身份认证重建学在浙大 session 并重试当前路由
            sessionRefreshed = true;
            final refreshed =
                await ensureSession(httpClient, forceRefresh: true);
            if (refreshed != null) {
              session = refreshed;
              i--;
              continue;
            }
          }
        }
      } catch (e) {
        debugPrint('fetchActivityDetails ($uri) error: $e');
      }
    }

    return bestResult;
  }

  /// 查询指定作业的提交记录（包含学生已上传文件、提交说明、得分及教师反馈）
  static Future<Map<String, dynamic>?> fetchActivitySubmissions(
    HttpClient httpClient,
    String activityId, {
    Cookie? sessionCookie,
  }) async {
    if (activityId.isEmpty) return null;
    var session = sessionCookie ?? cachedSession;
    session ??= await ensureSession(httpClient);
    if (session == null) return null;

    final uri = Uri.parse(
        'https://courses.zju.edu.cn/api/activities/$activityId/submissions');
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final request = await httpClient.getUrl(uri).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        request.followRedirects = false;
        request.cookies.add(session!);
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');

        final response = await request.close().timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        if (response.statusCode == HttpStatus.ok) {
          final body = await readResponseBody(
            response,
            context: '学在浙大作业提交记录接口',
          );
          if (looksLikeHtml(body)) {
            if (attempt == 0) {
              final refreshed =
                  await ensureSession(httpClient, forceRefresh: true);
              if (refreshed != null) {
                session = refreshed;
                continue;
              }
            }
            return null;
          }
          return decodeJsonMap(body, context: '学在浙大作业提交记录');
        }
        await response.drain<void>();
        if (attempt == 0 &&
            (response.statusCode == HttpStatus.unauthorized ||
                isHttpRedirectStatus(response.statusCode))) {
          final refreshed =
              await ensureSession(httpClient, forceRefresh: true);
          if (refreshed != null) {
            session = refreshed;
            continue;
          }
        }
        return null;
      } catch (e) {
        debugPrint('fetchActivitySubmissions error: $e');
        return null;
      }
    }
    return null;
  }

  static String _lookupMimeType(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.zip')) return 'application/zip';
    if (lower.endsWith('.rar')) return 'application/x-rar-compressed';
    if (lower.endsWith('.7z')) return 'application/x-7z-compressed';
    if (lower.endsWith('.tar') || lower.endsWith('.gz')) {
      return 'application/gzip';
    }
    if (lower.endsWith('.doc')) return 'application/msword';
    if (lower.endsWith('.docx')) {
      return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    }
    if (lower.endsWith('.xls')) return 'application/vnd.ms-excel';
    if (lower.endsWith('.xlsx')) {
      return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    }
    if (lower.endsWith('.ppt')) return 'application/vnd.ms-powerpoint';
    if (lower.endsWith('.pptx')) {
      return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
    }
    if (lower.endsWith('.txt') ||
        lower.endsWith('.c') ||
        lower.endsWith('.cpp') ||
        lower.endsWith('.h') ||
        lower.endsWith('.py') ||
        lower.endsWith('.java') ||
        lower.endsWith('.dart') ||
        lower.endsWith('.js') ||
        lower.endsWith('.ts') ||
        lower.endsWith('.html') ||
        lower.endsWith('.json') ||
        lower.endsWith('.md')) {
      return 'text/plain;charset=utf-8';
    }
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    return 'application/octet-stream';
  }

  static ({List<int> prefix, List<int> suffix}) _buildMultipartEnvelope({
    required String boundary,
    required String fileName,
    String parentType = 'submission_upload',
    int parentId = 0,
    bool includeParentFields = true,
    Map<String, dynamic>? extraFormFields,
  }) {
    final safeName = fileName.replaceAll('"', '_');
    final prefixBuffer = StringBuffer();
    if (extraFormFields != null && extraFormFields.isNotEmpty) {
      extraFormFields.forEach((key, value) {
        if (key.isNotEmpty && value != null) {
          final safeKey = key.replaceAll('"', '_');
          prefixBuffer.write(
              '--$boundary\r\nContent-Disposition: form-data; name="$safeKey"\r\n\r\n$value\r\n');
        }
      });
    }
    if (includeParentFields) {
      prefixBuffer.write(
          '--$boundary\r\nContent-Disposition: form-data; name="parent_type"\r\n\r\n$parentType\r\n');
      prefixBuffer.write(
          '--$boundary\r\nContent-Disposition: form-data; name="parent_id"\r\n\r\n$parentId\r\n');
    }
    final mimeType = _lookupMimeType(fileName);
    prefixBuffer.write(
        '--$boundary\r\nContent-Disposition: form-data; name="file"; filename="$safeName"\r\nContent-Type: $mimeType\r\n\r\n');
    return (
      prefix: utf8.encode(prefixBuffer.toString()),
      suffix: utf8.encode('\r\n--$boundary--\r\n'),
    );
  }

  static Stream<List<int>> _openMemoryChunkStream(
    List<int> bytes, {
    int chunkSize = 64 * 1024,
  }) async* {
    if (bytes.isEmpty) return;
    final typed = bytes is Uint8List ? bytes : null;
    var offset = 0;
    while (offset < bytes.length) {
      final end =
          offset + chunkSize < bytes.length ? offset + chunkSize : bytes.length;
      yield typed != null
          ? Uint8List.sublistView(typed, offset, end)
          : bytes.sublist(offset, end);
      offset = end;
    }
  }

  /// 分块流式写入请求体并实时回调已发送字节数（支持磁盘文件流直传，33MB~300MB 大附件零内存暴涨）
  static Future<void> _writeRequestStreamWithProgress(
    HttpClientRequest req, {
    required Stream<List<int>> Function() openStream,
    required int fileLength,
    List<int>? prefixBytes,
    List<int>? suffixBytes,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final totalPayloadLength = (prefixBytes?.length ?? 0) +
        fileLength +
        (suffixBytes?.length ?? 0);
    req.contentLength = totalPayloadLength;
    req.bufferOutput = false;

    if (prefixBytes != null && prefixBytes.isNotEmpty) {
      req.add(prefixBytes);
    }

    if (fileLength <= 0) {
      onProgress?.call(0, 0);
    } else {
      const flushThreshold = 256 * 1024;
      const chunkSliceSize = 64 * 1024;
      var sent = 0;
      var unflushed = 0;
      var lastReported = -1;
      // 套接字写入阶段最多汇报至 92%，剩余 8% 待服务器真正响应确认后再补齐，避免提前跑满后等待或回退
      final maxSocketReported = fileLength > 1
          ? (fileLength * 0.92).round().clamp(1, fileLength - 1)
          : 0;

      await for (final rawChunk in openStream()) {
        if (rawChunk.isEmpty) continue;
        final typed = rawChunk is Uint8List ? rawChunk : null;
        var offset = 0;
        while (offset < rawChunk.length) {
          final end = offset + chunkSliceSize < rawChunk.length
              ? offset + chunkSliceSize
              : rawChunk.length;
          final piece = typed != null
              ? Uint8List.sublistView(typed, offset, end)
              : (offset == 0 && end == rawChunk.length
                  ? rawChunk
                  : rawChunk.sublist(offset, end));
          req.add(piece);
          final len = end - offset;
          sent += len;
          unflushed += len;
          offset = end;

          if (unflushed >= flushThreshold) {
            await req.flush().timeout(
                  const Duration(seconds: 45),
                  onTimeout: () => throw requestTimeout(),
                );
            unflushed = 0;
          }

          final reported = fileLength > 1
              ? ((sent / fileLength) * maxSocketReported)
                  .round()
                  .clamp(0, maxSocketReported)
              : 0;
          if (reported > lastReported) {
            lastReported = reported;
            onProgress?.call(reported, fileLength);
          }
        }
      }
    }

    if (suffixBytes != null && suffixBytes.isNotEmpty) {
      req.add(suffixBytes);
    }
    await req.flush().timeout(
          const Duration(seconds: 45),
          onTimeout: () => throw requestTimeout(),
        );
  }

  static Future<void> _notifyUploadFinish(
    HttpClient httpClient,
    Cookie session,
    int uploadId,
  ) async {
    final endpoints = [
      Uri.parse('https://courses.zju.edu.cn/api/uploads/$uploadId/finish'),
      Uri.parse('https://courses.zju.edu.cn/api/uploads/$uploadId/success'),
    ];
    for (final uri in endpoints) {
      try {
        final req =
            await httpClient.postUrl(uri).timeout(const Duration(seconds: 6));
        req.followRedirects = false;
        req.cookies.add(session);
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        req.contentLength = 2;
        req.write('{}');
        final resp = await req.close();
        await resp.drain<void>();
        if (resp.statusCode == HttpStatus.ok ||
            resp.statusCode == HttpStatus.noContent) {
          break;
        }
      } catch (_) {}
    }
  }

  static bool _uploadResponseIndicatesSuccess(
    int statusCode,
    String responseBody,
  ) {
    if (statusCode != HttpStatus.ok &&
        statusCode != HttpStatus.created &&
        statusCode != HttpStatus.noContent) {
      return false;
    }
    final trimmed = responseBody.trim();
    if (trimmed.isEmpty) return true;
    if (looksLikeHtml(trimmed)) return false;
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          final st = decoded['status']?.toString().toUpperCase();
          if (st == 'ERROR' || st == 'FAIL' || st == 'FAILED') {
            return false;
          }
          if (decoded['error'] != null &&
              decoded['error'].toString().trim().isNotEmpty) {
            return false;
          }
        }
      } catch (_) {}
    }
    return true;
  }

  static bool _uploadResponseConfirmedFileKey(String responseBody) {
    final trimmed = responseBody.trim();
    if (!trimmed.startsWith('{')) return false;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final fk = decoded['file_key']?.toString();
        if (fk != null && fk.isNotEmpty) return true;
        if (decoded['status']?.toString() == 'ready') return true;
      }
    } catch (_) {}
    return false;
  }

  static Future<bool> _streamToUploadUrl({
    required HttpClient httpClient,
    required Cookie session,
    required String uploadUrlStr,
    required String fileName,
    required Stream<List<int>> Function() openStream,
    required int fileLength,
    required int uploadId,
    Map<String, dynamic>? extraFormFields,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final uploadUri = uploadUrlStr.startsWith('http')
        ? Uri.parse(uploadUrlStr)
        : Uri.parse('https://courses.zju.edu.cn$uploadUrlStr');

    final hostLower = uploadUri.host.toLowerCase();
    final isZjuDomain =
        hostLower == 'zju.edu.cn' || hostLower.endsWith('.zju.edu.cn');
    final isCloudPresignedOss = !isZjuDomain &&
        (hostLower.contains('aliyuncs.com') ||
            hostLower.contains('amazonaws.com') ||
            hostLower.contains('myhuaweicloud.com') ||
            uploadUri.queryParameters.containsKey('OSSAccessKeyId') ||
            uploadUri.queryParameters.containsKey('Signature') ||
            uploadUri.queryParameters.containsKey('X-Amz-Signature'));

    Future<bool> sendMultipart({
      required String method,
      required bool attachSessionCookie,
      Map<String, dynamic>? formFields,
    }) async {
      try {
        final boundary =
            '----TronStreamBoundary${DateTime.now().millisecondsSinceEpoch}';
        final env = _buildMultipartEnvelope(
          boundary: boundary,
          fileName: fileName,
          includeParentFields: false,
          extraFormFields: formFields,
        );
        final req = await httpClient.openUrl(method, uploadUri).timeout(
              const Duration(seconds: 30),
              onTimeout: () => throw requestTimeout(),
            );
        req.followRedirects = false;
        if (attachSessionCookie) {
          req.cookies.add(session);
        }
        if (isZjuDomain) {
          req.headers.set('Origin', 'https://courses.zju.edu.cn');
          req.headers.set(
            HttpHeaders.refererHeader,
            'https://courses.zju.edu.cn/',
          );
        }
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          'multipart/form-data; boundary=$boundary',
        );
        req.headers.set(HttpHeaders.acceptHeader, 'application/json, */*');
        await _writeRequestStreamWithProgress(
          req,
          openStream: openStream,
          fileLength: fileLength,
          prefixBytes: env.prefix,
          suffixBytes: env.suffix,
          onProgress: onProgress,
        );
        final resp = await req.close().timeout(
              const Duration(seconds: 180),
              onTimeout: () => throw requestTimeout(),
            );
        final body = await readResponseBody(
          resp,
          context: '学在浙大文件流直传($method)',
        );
        if (_uploadResponseIndicatesSuccess(resp.statusCode, body)) {
          if (!_uploadResponseConfirmedFileKey(body) &&
              uploadUri.port != 8443) {
            await _notifyUploadFinish(httpClient, session, uploadId);
          }
          onProgress?.call(fileLength, fileLength);
          return true;
        }
        lastUploadError =
            '直传接口($method ${uploadUri.host}:${uploadUri.port}) 返回 HTTP ${resp.statusCode}'
            '${body.trim().isNotEmpty ? "：${responseSummary(body)}" : ""}';
      } catch (e) {
        lastUploadError = '直传接口($method) 网络异常：$e';
        debugPrint('_streamToUploadUrl sendMultipart($method) error: $e');
      }
      return false;
    }

    Future<bool> sendRawPut({required bool attachSessionCookie}) async {
      try {
        final putReq = await httpClient.putUrl(uploadUri).timeout(
              const Duration(seconds: 30),
              onTimeout: () => throw requestTimeout(),
            );
        putReq.followRedirects = false;
        if (attachSessionCookie) {
          putReq.cookies.add(session);
        }
        putReq.headers
            .set(HttpHeaders.contentTypeHeader, _lookupMimeType(fileName));
        await _writeRequestStreamWithProgress(
          putReq,
          openStream: openStream,
          fileLength: fileLength,
          onProgress: onProgress,
        );
        final putResp = await putReq.close().timeout(
              const Duration(seconds: 180),
              onTimeout: () => throw requestTimeout(),
            );
        final body = await readResponseBody(
          putResp,
          context: '学在浙大对象存储PUT直传',
        );
        if (_uploadResponseIndicatesSuccess(putResp.statusCode, body)) {
          if (!_uploadResponseConfirmedFileKey(body) &&
              uploadUri.port != 8443) {
            await _notifyUploadFinish(httpClient, session, uploadId);
          }
          onProgress?.call(fileLength, fileLength);
          return true;
        }
        lastUploadError =
            'PUT 直传返回 HTTP ${putResp.statusCode}'
            '${body.trim().isNotEmpty ? "：${responseSummary(body)}" : ""}';
      } catch (e) {
        lastUploadError = 'PUT 直传网络异常：$e';
        debugPrint('_streamToUploadUrl sendRawPut error: $e');
      }
      return false;
    }

    // 1. 若凭据携带对象存储预签名表单字段（如 upload_form_params / upload_params），优先表单 POST
    if (extraFormFields != null && extraFormFields.isNotEmpty) {
      if (await sendMultipart(
        method: 'POST',
        attachSessionCookie: isZjuDomain,
        formFields: extraFormFields,
      )) {
        return true;
      }
    }

    // 2. 外部云厂商预签名对象存储（OSS/S3/OBS）：优先无 Cookie 原始二进制 PUT
    if (isCloudPresignedOss) {
      if (await sendRawPut(attachSessionCookie: false)) return true;
      if (await sendMultipart(method: 'PUT', attachSessionCookie: false)) {
        return true;
      }
      if (await sendMultipart(method: 'POST', attachSessionCookie: false)) {
        return true;
      }
      return false;
    }

    // 3. 学在浙大现网专用上传微服务（如 https://courses.zju.edu.cn:8443/upload/file/<id>?timestamp=...&token=...）：
    //    实测要求 HTTP PUT + multipart/form-data (name="file")，成功后直接返回 {"file_key": "..."} 并将资源置为 ready！
    if (await sendMultipart(
      method: 'PUT',
      attachSessionCookie: isZjuDomain,
    )) {
      return true;
    }
    if (await sendMultipart(
      method: 'POST',
      attachSessionCookie: isZjuDomain,
    )) {
      return true;
    }
    if (await sendRawPut(attachSessionCookie: isZjuDomain)) {
      return true;
    }
    return false;
  }

  /// 上传作业附件文件至学在浙大服务器（优先两阶段凭据流式直传，支持磁盘文件流直传大附件），返回 uploadId
  static Future<int?> uploadSubmissionFile(
    HttpClient httpClient, {
    required String fileName,
    List<int>? fileBytes,
    String? filePath,
    int? fileSize,
    String? activityId,
    String? courseId,
    Cookie? sessionCookie,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    lastUploadError = null;

    Stream<List<int>> Function()? openStream;
    int resolvedSize = fileSize ?? 0;

    if (filePath != null && filePath.trim().isNotEmpty) {
      final diskFile = File(filePath);
      if (await diskFile.exists()) {
        final diskLen = await diskFile.length();
        if (diskLen > 0) {
          resolvedSize = diskLen;
          openStream = () => diskFile.openRead();
        }
      }
    }
    if (openStream == null && fileBytes != null) {
      resolvedSize = fileBytes.length;
      openStream = () => _openMemoryChunkStream(fileBytes);
    }
    if (openStream == null || resolvedSize <= 0) {
      lastUploadError = '本地附件文件为空或无法读取';
      return null;
    }

    var currentSession = sessionCookie ?? cachedSession;
    if (currentSession == null) {
      currentSession = await ensureSession(httpClient);
      if (currentSession == null) {
        lastUploadError = '学在浙大未登录或统一身份认证凭据无效';
        return null;
      }
    }
    Cookie activeSession = currentSession;

    // 策略 1（官方默认）：两阶段凭据上传（先发轻量 JSON 申请上传凭据，拿到 upload_url 后流式直传文件字节）
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final ticketUri = Uri.parse('https://courses.zju.edu.cn/api/uploads');
        final ticketReq = await httpClient.postUrl(ticketUri).timeout(
              const Duration(seconds: 15),
              onTimeout: () => throw requestTimeout(),
            );
        ticketReq.followRedirects = false;
        ticketReq.cookies.add(activeSession);
        ticketReq.headers.set(
            HttpHeaders.contentTypeHeader, 'application/json;charset=utf-8');
        ticketReq.headers.set(HttpHeaders.acceptHeader, 'application/json');
        ticketReq.headers.set('Origin', 'https://courses.zju.edu.cn');
        ticketReq.headers.set(
            HttpHeaders.refererHeader, 'https://courses.zju.edu.cn/');

        final ticketPayload = jsonEncode({
          'name': fileName,
          'size': resolvedSize,
          'parent_type': 'submission_upload',
          'parent_id': 0,
          'is_scorm': false,
          'is_marked_attachment': false,
          'embed_material_type': '',
        });
        final payloadBytes = utf8.encode(ticketPayload);
        ticketReq.contentLength = payloadBytes.length;
        ticketReq.add(payloadBytes);

        final ticketResp = await ticketReq.close().timeout(
              const Duration(seconds: 20),
              onTimeout: () => throw requestTimeout(),
            );
        if (ticketResp.statusCode == HttpStatus.ok ||
            ticketResp.statusCode == HttpStatus.created) {
          final ticketBody =
              await readResponseBody(ticketResp, context: '学在浙大上传凭据接口');
          if (looksLikeHtml(ticketBody)) {
            if (attempt == 0) {
              final refreshed =
                  await ensureSession(httpClient, forceRefresh: true);
              if (refreshed != null) {
                activeSession = refreshed;
                continue;
              }
            }
            lastUploadError = '学在浙大登录会话已失效，请重新登录';
            break;
          }
          final ticketJson = decodeJsonMap(ticketBody, context: '学在浙大上传凭据');
          final uploadId = (ticketJson['id'] as num?)?.toInt();
          final uploadUrlStr = ticketJson['upload_url']?.toString();
          final rawFormParams =
              ticketJson['upload_form_params'] ?? ticketJson['upload_params'];
          final extraFormFields = rawFormParams is Map
              ? Map<String, dynamic>.from(rawFormParams)
              : null;

          if (uploadId != null) {
            if (uploadUrlStr == null || uploadUrlStr.isEmpty) {
              onProgress?.call(resolvedSize, resolvedSize);
              return uploadId;
            }
            final streamed = await _streamToUploadUrl(
              httpClient: httpClient,
              session: activeSession,
              uploadUrlStr: uploadUrlStr,
              fileName: fileName,
              openStream: openStream,
              fileLength: resolvedSize,
              uploadId: uploadId,
              extraFormFields: extraFormFields,
              onProgress: onProgress,
            );
            if (streamed) {
              lastUploadError = null;
              return uploadId;
            }
          }
          break;
        } else {
          final errBody = await readResponseBody(
            ticketResp,
            context: '学在浙大上传凭据异常响应',
          );
          if (attempt == 0 &&
              (ticketResp.statusCode == HttpStatus.unauthorized ||
                  isHttpRedirectStatus(ticketResp.statusCode))) {
            final refreshed =
                await ensureSession(httpClient, forceRefresh: true);
            if (refreshed != null) {
              activeSession = refreshed;
              continue;
            }
          }
          lastUploadError =
              '申请上传凭据失败（HTTP ${ticketResp.statusCode}'
              '${errBody.trim().isNotEmpty ? "：${responseSummary(errBody)}" : ""}）';
          DiagnosticLogService.instance.record(
            level: CelechronLogLevel.warning,
            module: '学在浙大作业上传',
            operation: 'requestUploadTicket',
            requestUri: ticketUri,
            statusCode: ticketResp.statusCode,
            message: lastUploadError,
          );
          break;
        }
      } catch (e) {
        lastUploadError = '申请上传凭据异常：$e';
        debugPrint('uploadSubmissionFile Strategy 1 (ticketed) error: $e');
        if (attempt == 0) {
          continue;
        }
        break;
      }
    }

    // 策略 2（回退，仅在文件 <= 20MB 时尝试主站直传，避免超大文件在 :443 API 网关触发 413 浪费流量）
    if (resolvedSize <= 20 * 1024 * 1024) {
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          final boundary =
              '----TronClassBoundary${DateTime.now().millisecondsSinceEpoch}';
          final env = _buildMultipartEnvelope(
            boundary: boundary,
            fileName: fileName,
          );

          final uploadUri = Uri.parse('https://courses.zju.edu.cn/api/uploads');
          final req = await httpClient.postUrl(uploadUri).timeout(
                const Duration(seconds: 35),
                onTimeout: () => throw requestTimeout(),
              );
          req.followRedirects = false;
          req.cookies.add(activeSession);
          req.headers.set(HttpHeaders.contentTypeHeader,
              'multipart/form-data; boundary=$boundary');
          req.headers.set(HttpHeaders.acceptHeader, 'application/json');
          await _writeRequestStreamWithProgress(
            req,
            openStream: openStream,
            fileLength: resolvedSize,
            prefixBytes: env.prefix,
            suffixBytes: env.suffix,
            onProgress: onProgress,
          );

          final resp = await req.close().timeout(
                const Duration(seconds: 120),
                onTimeout: () => throw requestTimeout(),
              );

          if (resp.statusCode == HttpStatus.ok ||
              resp.statusCode == HttpStatus.created) {
            final body = await readResponseBody(resp, context: '学在浙大直接上传接口');
            if (looksLikeHtml(body)) {
              if (attempt == 0) {
                final refreshed =
                    await ensureSession(httpClient, forceRefresh: true);
                if (refreshed != null) {
                  activeSession = refreshed;
                  continue;
                }
              }
              break;
            }
            final json = decodeJsonMap(body, context: '学在浙大上传响应');
            final uploadId = (json['id'] as num?)?.toInt();
            final uploadUrlStr = json['upload_url']?.toString();
            final rawFormParams =
                json['upload_form_params'] ?? json['upload_params'];
            final extraFormFields = rawFormParams is Map
                ? Map<String, dynamic>.from(rawFormParams)
                : null;

            if (uploadId != null) {
              if (uploadUrlStr == null || uploadUrlStr.isEmpty) {
                lastUploadError = null;
                onProgress?.call(resolvedSize, resolvedSize);
                return uploadId;
              }
              final streamed = await _streamToUploadUrl(
                httpClient: httpClient,
                session: activeSession,
                uploadUrlStr: uploadUrlStr,
                fileName: fileName,
                openStream: openStream,
                fileLength: resolvedSize,
                uploadId: uploadId,
                extraFormFields: extraFormFields,
                onProgress: onProgress,
              );
              if (streamed) {
                lastUploadError = null;
                return uploadId;
              }
            }
            break;
          } else {
            await resp.drain<void>();
            if (attempt == 0 &&
                (resp.statusCode == HttpStatus.unauthorized ||
                    isHttpRedirectStatus(resp.statusCode))) {
              final refreshed =
                  await ensureSession(httpClient, forceRefresh: true);
              if (refreshed != null) {
                activeSession = refreshed;
                continue;
              }
            }
            break;
          }
        } catch (e) {
          debugPrint(
              'uploadSubmissionFile Strategy 2 (direct multipart) error: $e');
          break;
        }
      }
    }

    // 策略 3（回退，同样仅限 <= 20MB）：课程级接口（POST /api/courses/$courseId/uploads）
    if (courseId != null &&
        courseId.isNotEmpty &&
        resolvedSize <= 20 * 1024 * 1024) {
      try {
        final boundary =
            '----TronClassBoundary${DateTime.now().millisecondsSinceEpoch}';
        final env = _buildMultipartEnvelope(
          boundary: boundary,
          fileName: fileName,
          parentType: 'submission',
        );

        final courseUploadUri = Uri.parse(
            'https://courses.zju.edu.cn/api/courses/$courseId/uploads');
        final req = await httpClient.postUrl(courseUploadUri).timeout(
              const Duration(seconds: 35),
              onTimeout: () => throw requestTimeout(),
            );
        req.followRedirects = false;
        req.cookies.add(activeSession);
        req.headers.set(HttpHeaders.contentTypeHeader,
            'multipart/form-data; boundary=$boundary');
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        await _writeRequestStreamWithProgress(
          req,
          openStream: openStream,
          fileLength: resolvedSize,
          prefixBytes: env.prefix,
          suffixBytes: env.suffix,
          onProgress: onProgress,
        );

        final resp = await req.close().timeout(
              const Duration(seconds: 120),
              onTimeout: () => throw requestTimeout(),
            );
        if (resp.statusCode == HttpStatus.ok ||
            resp.statusCode == HttpStatus.created) {
          final body = await readResponseBody(resp, context: '课程级上传响应');
          if (!looksLikeHtml(body)) {
            final json = decodeJsonMap(body, context: '课程级上传响应');
            final uploadId = (json['id'] as num?)?.toInt();
            if (uploadId != null) {
              lastUploadError = null;
              onProgress?.call(resolvedSize, resolvedSize);
              return uploadId;
            }
          }
        } else {
          await resp.drain<void>();
        }
      } catch (e) {
        debugPrint(
            'uploadSubmissionFile Strategy 3 (course uploads) error: $e');
      }
    }

    DiagnosticLogService.instance.record(
      level: CelechronLogLevel.error,
      module: '学在浙大作业上传',
      operation: 'uploadSubmissionFile',
      message: '附件 $fileName ($resolvedSize bytes) 上传失败：${lastUploadError ?? "未知原因"}',
    );
    return null;
  }

  /// 提交作业（指定活动 ID、已上传附件 ID 列表、留言与文本内容）
  static Future<bool> submitHomework(
    HttpClient httpClient, {
    required String activityId,
    required List<int> uploadIds,
    String? courseId,
    String? comment,
    String? content,
    Cookie? sessionCookie,
  }) async {
    lastSubmitError = null;
    var session = sessionCookie ?? cachedSession;
    if (session == null) {
      session = await ensureSession(httpClient);
      if (session == null) {
        lastSubmitError = '学在浙大未登录或会话无效';
        return false;
      }
    }

    final candidateUris = <Uri>[
      Uri.parse(
          'https://courses.zju.edu.cn/api/course/activities/$activityId/submissions'),
      Uri.parse(
          'https://courses.zju.edu.cn/api/activities/$activityId/submissions'),
    ];
    if (courseId != null && courseId.isNotEmpty) {
      candidateUris.insert(
          0,
          Uri.parse(
              'https://courses.zju.edu.cn/api/courses/$courseId/homework-activities/$activityId/submissions'));
      candidateUris.insert(
          1,
          Uri.parse(
              'https://courses.zju.edu.cn/api/course/$courseId/homework-activities/$activityId/submissions'));
    }

    var sessionRefreshed = false;
    final payloadBytes = utf8.encode(jsonEncode({
      'uploads': uploadIds,
      'comment': comment ?? '',
      'is_draft': false,
      'content': content ?? '',
    }));

    for (var i = 0; i < candidateUris.length; i++) {
      final uri = candidateUris[i];
      try {
        final request = await httpClient.postUrl(uri).timeout(
              const Duration(seconds: 15),
              onTimeout: () => throw requestTimeout(),
            );
        request.followRedirects = false;
        request.cookies.add(session!);
        request.headers.set(
            HttpHeaders.contentTypeHeader, 'application/json;charset=utf-8');
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        request.headers.set('Origin', 'https://courses.zju.edu.cn');
        request.headers.set(
            HttpHeaders.refererHeader, 'https://courses.zju.edu.cn/');
        request.contentLength = payloadBytes.length;
        request.add(payloadBytes);

        final response = await request.close().timeout(
              const Duration(seconds: 20),
              onTimeout: () => throw requestTimeout(),
            );

        if (response.statusCode == HttpStatus.ok ||
            response.statusCode == HttpStatus.created ||
            response.statusCode == HttpStatus.noContent) {
          final body = await readResponseBody(
            response,
            context: '学在浙大作业提交响应',
          );
          if (looksLikeHtml(body)) {
            if (!sessionRefreshed) {
              sessionRefreshed = true;
              final refreshed =
                  await ensureSession(httpClient, forceRefresh: true);
              if (refreshed != null) {
                session = refreshed;
                i--;
                continue;
              }
            }
            lastSubmitError = '学在浙大会话已过期';
            continue;
          }
          lastSubmitError = null;
          return true;
        }

        final errBody = await readResponseBody(
          response,
          context: '学在浙大作业提交异常响应',
        );
        if (!sessionRefreshed &&
            (response.statusCode == HttpStatus.unauthorized ||
                isHttpRedirectStatus(response.statusCode))) {
          sessionRefreshed = true;
          final refreshed =
              await ensureSession(httpClient, forceRefresh: true);
          if (refreshed != null) {
            session = refreshed;
            i--;
            continue;
          }
        }
        if (response.statusCode != HttpStatus.notFound &&
            response.statusCode != HttpStatus.methodNotAllowed) {
          String? serverMsg;
          try {
            final errJson = jsonDecode(errBody);
            if (errJson is Map) {
              serverMsg = (errJson['message'] ?? errJson['error'])?.toString();
            }
          } catch (_) {}
          lastSubmitError = serverMsg != null && serverMsg.trim().isNotEmpty
              ? 'HTTP ${response.statusCode}：$serverMsg'
              : 'HTTP ${response.statusCode}';
        }
      } catch (e) {
        lastSubmitError = '$e';
        debugPrint('submitHomework ($uri) error: $e');
      }
    }

    return false;
  }

  /// 轻量快速拉取学在浙大待办列表并同步完成状态（供系统分享选作业弹窗秒级刷新使用，不触发教务全量爬虫）
  static Future<List<Todo>?> fetchLiveTodosFast(
    HttpClient httpClient, {
    DatabaseHelper? db,
  }) async {
    var session = cachedSession ?? await ensureSession(httpClient);
    if (session == null) return null;

    Map<String, dynamic>? todoData;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final req = await httpClient.getUrl(_todoUri).timeout(
              const Duration(seconds: 8),
              onTimeout: () => throw requestTimeout(),
            );
        req.followRedirects = false;
        req.cookies.add(session!);
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        final resp = await req.close().timeout(
              const Duration(seconds: 8),
              onTimeout: () => throw requestTimeout(),
            );
        if (resp.statusCode == HttpStatus.ok) {
          final body = await readResponseBody(resp, context: '学在浙大快速待办拉取');
          if (!looksLikeHtml(body)) {
            final parsed = decodeJsonMap(body, context: '学在浙大快速待办');
            if (!jsonIndicatesAuthenticationFailure(parsed)) {
              todoData = parsed;
              break;
            }
          }
        } else {
          await resp.drain<void>();
        }
        if (attempt == 0) {
          final refreshed = await ensureSession(httpClient, forceRefresh: true);
          if (refreshed != null) {
            session = refreshed;
            continue;
          }
        }
      } catch (e) {
        debugPrint('fetchLiveTodosFast error: $e');
        if (attempt == 0) continue;
      }
      break;
    }

    if (todoData == null) return null;
    try {
      final rawJson = jsonEncode(todoData);
      await db?.setCachedWebPage('courses_todo', rawJson);
      await db?.setCachedWebPage(
        'courses_todo_timestamp',
        DateTime.now().toUtc().toIso8601String(),
      );
    } catch (_) {}

    final todos = Todo.getAllFromCourses(todoData);
    final courseIds = todos
        .map((t) => t.resolvedCourseId)
        .where((cid) => cid.isNotEmpty)
        .toSet();
    if (courseIds.isNotEmpty) {
      try {
        final helper = Courses().._session = session;
        await helper._probeActivitiesCompleteness(httpClient, courseIds, todos);
      } catch (_) {}
    }
    return todos;
  }

  /// 撤回作业提交
  static Future<bool> retractHomework(
    HttpClient httpClient, {
    required String submissionId,
    String? activityId,
    Cookie? sessionCookie,
  }) async {
    var session = sessionCookie ?? cachedSession;
    session ??= await ensureSession(httpClient);
    if (session == null) return false;

    final uris = <Uri>[
      if (submissionId.isNotEmpty)
        Uri.parse(
            'https://courses.zju.edu.cn/api/submissions/$submissionId/retract'),
      if (activityId != null && activityId.isNotEmpty)
        Uri.parse(
            'https://courses.zju.edu.cn/api/course/activities/$activityId/submissions/retract'),
    ];
    var sessionRefreshed = false;

    for (var i = 0; i < uris.length; i++) {
      final uri = uris[i];
      try {
        final request = await httpClient.putUrl(uri).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        request.followRedirects = false;
        request.cookies.add(session!);
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');

        final response = await request.close().timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        final body = await readResponseBody(response, context: '撤回作业响应');
        if ((response.statusCode == HttpStatus.ok ||
                response.statusCode == HttpStatus.noContent) &&
            !looksLikeHtml(body)) {
          return true;
        }
        if (!sessionRefreshed &&
            (response.statusCode == HttpStatus.unauthorized ||
                isHttpRedirectStatus(response.statusCode) ||
                looksLikeHtml(body))) {
          sessionRefreshed = true;
          final refreshed =
              await ensureSession(httpClient, forceRefresh: true);
          if (refreshed != null) {
            session = refreshed;
            i--;
            continue;
          }
        }
      } catch (e) {
        debugPrint('retractHomework ($uri) error: $e');
      }
    }
    return false;
  }

  Future<void> _probeActivitiesCompleteness(
    HttpClient httpClient,
    Set<String> courseIds,
    List<Todo> todos,
  ) async {
    try {
      final futures = courseIds.map((cid) async {
        final res = await fetchActivityReadsForCourse(
          httpClient,
          cid,
          sessionCookie: _session,
        );
        return MapEntry(cid, res);
      });
      final results = await Future.wait(futures);

      for (final entry in results) {
        final data = entry.value;
        if (data == null) continue;
        final rawReads = asDynamicList(data['activity_reads']);
        if (rawReads == null) continue;

        for (final item in rawReads) {
          final m = asStringMap(item);
          if (m == null) continue;
          final aid = m['activity_id']?.toString() ?? '';
          if (aid.isEmpty) continue;
          final completeness = asString(m['completeness']) ?? '';
          final subData = asStringMap(m['data']);
          final score = (subData?['score'] as num?)?.toDouble();
          final submittedAtStr = asString(subData?['submitted_at']);
          final submittedAt = DateTime.tryParse(submittedAtStr ?? '');
          final isDraft = asBool(subData?['is_draft']) ?? false;

          final isSubmitted =
              (score != null) || (completeness == 'full' && !isDraft);

          for (final todo in todos) {
            if (todo.id == aid) {
              todo.completeness = completeness;
              todo.score = score;
              todo.submittedAt = isSubmitted ? submittedAt : null;
              if (score != null) {
                todo.submissionStatus = HomeworkSubmissionStatus.graded;
              } else if (completeness == 'full' && !isDraft) {
                todo.submissionStatus = HomeworkSubmissionStatus.submitted;
              } else {
                todo.submissionStatus = HomeworkSubmissionStatus.unsubmitted;
              }
            }
          }

          TodoTaskSync.recordHomeworkStatus(
            aid,
            completeness: completeness,
            score: score,
            submittedAt: isSubmitted ? submittedAt : null,
            clearIfIncomplete: !isSubmitted,
          );
        }
      }
    } catch (e) {
      debugPrint('_probeActivitiesCompleteness error: $e');
    }
  }

  DatabaseHelper? _db;
  Cookie? _session;
  Cookie? _iPlanetDirectoryPro;
  Future<bool>? _loginFuture;

  set db(DatabaseHelper? db) {
    _db = db;
  }

  Future<Tuple3<Exception?, List<Todo>, DataSourceStatus>> getTodo(
      HttpClient httpClient) async {
    // 认证失败只允许重建一次业务 SESSION；网络或解析失败直接进入缓存降级。
    try {
      var relogged = false;
      if (_session == null) {
        if (_iPlanetDirectoryPro != null) {
          await login(httpClient, _iPlanetDirectoryPro);
          relogged = true;
        } else {
          throw AuthenticationExpiredException("学在浙大：未登录");
        }
      }
      Map<String, dynamic> data;
      final attemptedSession = _session;
      try {
        data = await _fetchTodo(httpClient, relogged: relogged);
      } on AuthenticationExpiredException catch (firstError) {
        if (_iPlanetDirectoryPro == null || relogged) {
          throw LoginExpiredException(
            "学在浙大：登录态已失效，请手动重新登录",
            details: detailedErrorText(firstError),
          );
        }
        try {
          if (identical(_session, attemptedSession)) {
            _session = null;
            await login(httpClient, _iPlanetDirectoryPro);
          }
          data = await _fetchTodo(
            httpClient,
            relogged: true,
            retried: true,
          );
        } on AuthenticationExpiredException catch (secondError) {
          throw LoginExpiredException(
            "学在浙大：自动重登失败，请手动重新登录",
            details: detailedErrorText(secondError),
            originalError: secondError,
          );
        }
      }
      final body = jsonEncode(data);
      await Future.wait([
        _db?.setCachedWebPage("courses_todo", body) ?? Future<void>.value(),
        _db?.setCachedWebPage(
              "courses_todo_timestamp",
              DateTime.now().toUtc().toIso8601String(),
            ) ??
            Future<void>.value(),
      ]);
      final todos = Todo.getAllFromCourses(data);
      if (todos.isNotEmpty && _session != null) {
        final courseIds = todos
            .map((t) => t.resolvedCourseId)
            .where((cid) => cid.isNotEmpty)
            .toSet();
        if (courseIds.isNotEmpty) {
          await _probeActivitiesCompleteness(httpClient, courseIds, todos);
        }
      }
      DiagnosticLogService.instance.record(
        module: '学在浙大作业',
        operation: 'fetchTodo',
        requestUri: _todoUri,
        message: '实时成功，${todos.length} 条',
      );
      return Tuple3(null, todos, DataSourceStatus.live);
    } on Object catch (error, stackTrace) {
      final exception = exceptionFrom(
        error,
        context: '学在浙大作业',
        requestUri: _todoUri,
        stackTrace: stackTrace,
      );
      final cached = _readCachedTodos();
      final status =
          cached.used ? DataSourceStatus.cache : DataSourceStatus.unavailable;
      DiagnosticLogService.instance.record(
        level: CelechronLogLevel.warning,
        module: '学在浙大作业',
        operation: 'fetchTodo',
        requestUri: _todoUri,
        cacheUsed: cached.used,
        message: cached.used
            ? '实时请求失败，使用缓存，${cached.todos.length} 条；'
                '缓存时间=${cached.cachedAt ?? '<未知>'}'
            : '实时请求失败，且没有可用缓存',
        error: error,
        stackTrace: stackTrace,
      );
      return Tuple3(exception, cached.todos, status);
    }
  }

  Future<Map<String, dynamic>> _fetchTodo(
    HttpClient httpClient, {
    bool relogged = false,
    bool retried = false,
  }) async {
    final request = await _createTodoRequest(httpClient);
    final response = await request.close().timeout(const Duration(seconds: 8),
        onTimeout: () => throw requestTimeout());
    final body = await readResponseText(
      response,
      context: '学在浙大作业接口',
      expectJson: true,
      requestUri: _todoUri,
      relogged: relogged,
      retried: retried,
    );
    final data =
        decodeJsonMap(body, context: '学在浙大作业接口；HTTP ${response.statusCode}');
    if (jsonIndicatesAuthenticationFailure(data)) {
      throw AuthenticationExpiredException(
          '学在浙大作业接口：登录态已失效；HTTP ${response.statusCode}'
          '；响应摘要：${responseSummary(body)}');
    }
    return data;
  }

  Future<HttpClientRequest> _createTodoRequest(HttpClient httpClient) async {
    final request = await httpClient.getUrl(_todoUri).timeout(
        const Duration(seconds: 8),
        onTimeout: () => throw requestTimeout());
    request.followRedirects = false;
    request.cookies.add(_session!);
    return request;
  }

  _CachedTodos _readCachedTodos() {
    final cached = _db?.getCachedWebPage("courses_todo");
    if (cached == null || cached.trim().isEmpty) {
      return const _CachedTodos([], false);
    }
    try {
      final todos = Todo.getAllFromCourses(
        decodeJsonMap(cached, context: '学在浙大作业缓存'),
      );
      for (final todo in todos) {
        final recorded = TodoTaskSync.getHomeworkStatus(todo.id);
        if (recorded != null) {
          todo.completeness = asString(recorded['completeness']);
          todo.score = (recorded['score'] as num?)?.toDouble();
          if (todo.score != null) {
            todo.submissionStatus = HomeworkSubmissionStatus.graded;
          } else if (todo.completeness == 'full') {
            todo.submissionStatus = HomeworkSubmissionStatus.submitted;
          }
        }
      }
      return _CachedTodos(
        todos,
        true,
        cachedAt: _db?.getCachedWebPage("courses_todo_timestamp"),
      );
    } on Object catch (error, stackTrace) {
      DiagnosticLogService.instance.record(
        level: CelechronLogLevel.warning,
        module: '学在浙大作业',
        operation: 'readCache',
        cacheUsed: false,
        error: error,
        stackTrace: stackTrace,
      );
      return const _CachedTodos([], false);
    }
  }

  Future<bool> login(HttpClient httpClient, Cookie? iPlanetDirectoryPro) async {
    if (iPlanetDirectoryPro == null) {
      throw AuthenticationExpiredException("学在浙大：统一身份认证凭据无效");
    }
    _iPlanetDirectoryPro = iPlanetDirectoryPro;

    final pending = _loginFuture;
    if (pending != null) return await pending;
    final login = _doLogin(httpClient, iPlanetDirectoryPro);
    _loginFuture = login;
    try {
      return await login;
    } finally {
      if (identical(_loginFuture, login)) _loginFuture = null;
    }
  }

  Future<bool> _doLogin(
    HttpClient httpClient,
    Cookie iPlanetDirectoryPro,
  ) async {
    _session = null;

    // 简单 CookieJar。
    // 相同 name + domain + path 的 Cookie 会被新值覆盖，
    // 避免重复发送旧 session。
    final cookieJar = <String, Cookie>{};
    final redirectTrace = <String>[];

    bool isExpiredCookie(Cookie cookie) {
      if (cookie.maxAge != null && cookie.maxAge! <= 0) {
        return true;
      }

      final expires = cookie.expires;
      return expires != null && expires.isBefore(DateTime.now());
    }

    String normalizedDomain(Cookie cookie, Uri source) {
      final rawDomain = cookie.domain;

      if (rawDomain == null || rawDomain.trim().isEmpty) {
        // Set-Cookie 没有 Domain 时，将其视为当前响应主机的 Cookie。
        return source.host.toLowerCase();
      }

      return rawDomain.trim().toLowerCase().replaceFirst(RegExp(r'^\.'), '');
    }

    String normalizedPath(Cookie cookie) {
      final path = cookie.path;
      if (path == null || path.trim().isEmpty) {
        return '/';
      }
      return path;
    }

    String cookieKey(Cookie cookie, Uri source) {
      return '${cookie.name}|'
          '${normalizedDomain(cookie, source)}|'
          '${normalizedPath(cookie)}';
    }

    void storeCookie(Cookie cookie, Uri source) {
      final key = cookieKey(cookie, source);

      if (isExpiredCookie(cookie)) {
        cookieJar.remove(key);
        return;
      }

      // 保存 Cookie 来源范围，便于后续按照域名和路径筛选。
      if (cookie.domain == null || cookie.domain!.trim().isEmpty) {
        cookie.domain = source.host.toLowerCase();
      }

      if (cookie.path == null || cookie.path!.trim().isEmpty) {
        cookie.path = '/';
      }

      cookieJar[key] = cookie;
    }

    bool cookieMatchesUri(Cookie cookie, Uri uri) {
      if (isExpiredCookie(cookie)) {
        return false;
      }

      if (cookie.secure && uri.scheme != 'https') {
        return false;
      }

      final rawDomain = cookie.domain;
      if (rawDomain == null || rawDomain.trim().isEmpty) {
        return false;
      }

      final domain =
          rawDomain.trim().toLowerCase().replaceFirst(RegExp(r'^\.'), '');

      final host = uri.host.toLowerCase();

      final domainMatches = host == domain || host.endsWith('.$domain');

      if (!domainMatches) {
        return false;
      }

      final path =
          cookie.path == null || cookie.path!.isEmpty ? '/' : cookie.path!;

      return uri.path.startsWith(path);
    }

    List<Cookie> cookiesFor(Uri uri) {
      return cookieJar.values
          .where((cookie) => cookieMatchesUri(cookie, uri))
          .toList();
    }

    String cookieNames(Iterable<Cookie> cookies) {
      final names = cookies.map((cookie) => cookie.name).toSet().toList()
        ..sort();

      return names.isEmpty ? '<无>' : names.join(', ');
    }

    // iPlanetDirectoryPro 的 domain 通常是 zju.edu.cn，
    // 因此可用于 identity、zjuam、courses 等子域。
    final trustedSsoCookie =
        Cookie(iPlanetDirectoryPro.name, iPlanetDirectoryPro.value)
          ..domain = 'zju.edu.cn'
          ..path = '/'
          ..secure = iPlanetDirectoryPro.secure;
    storeCookie(trustedSsoCookie, Uri.parse('https://zjuam.zju.edu.cn/'));

    var current = Uri.parse(
      'https://courses.zju.edu.cn/user/index',
    );

    // Keycloak/CAS 可能经过多次跳转，略微提高上限。
    for (var redirectCount = 0; redirectCount < 15; redirectCount++) {
      final outgoingCookies = cookiesFor(current);

      if (kDebugMode) {
        debugPrint(
          '[Courses.login] '
          'hop=$redirectCount, '
          'request=${sanitizedRequestUri(current)}, '
          '发送Cookie名称=${cookieNames(outgoingCookies)}',
        );
      }
      DiagnosticLogService.instance.record(
        module: '学在浙大登录',
        operation: 'redirectHop',
        requestUri: current,
        message:
            'hop=$redirectCount；发送Cookie名称=${cookieNames(outgoingCookies)}',
      );

      late HttpClientResponse response;
      for (var hopTry = 0; hopTry < 3; hopTry++) {
        try {
          final request = await httpClient.getUrl(current).timeout(
                const Duration(seconds: 10),
                onTimeout: () => throw requestTimeout(),
              );
          request.followRedirects = false;
          request.cookies.addAll(outgoingCookies);
          response = await request.close().timeout(
                const Duration(seconds: 10),
                onTimeout: () => throw requestTimeout(),
              );
          break;
        } on HandshakeException {
          if (hopTry == 2) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 350));
        } on SocketException {
          if (hopTry == 2) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
      }

      final responseCookies = List<Cookie>.from(response.cookies);

      // 必须在 current 更新前处理当前响应的 Cookie。
      for (final cookie in responseCookies) {
        storeCookie(cookie, current);

        // 只接受 courses.zju.edu.cn 返回的 session，
        // 避免把其他域名的同名 Cookie 当作业务会话。
        if (current.host == 'courses.zju.edu.cn' && cookie.name == 'session') {
          _session = isExpiredCookie(cookie) ? null : cookie;
          if (_session != null) {
            _persistSessionCookie(_session!);
          }
        }
      }

      final body = await readResponseBody(
        response,
        context: '学在浙大登录',
      );

      final location = response.headers.value(HttpHeaders.locationHeader);

      final redirectTarget =
          location == null ? null : current.resolve(location);

      final traceLine = [
        'hop=$redirectCount',
        '请求=${sanitizedRequestUri(current)}',
        'HTTP=${response.statusCode}',
        'Location=${redirectTarget == null ? '<无>' : sanitizedRequestUri(redirectTarget)}',
        '响应Cookie=${cookieNames(responseCookies)}',
        '已取得session=${_session != null ? '是' : '否'}',
      ].join('；');

      redirectTrace.add(traceLine);

      if (kDebugMode) {
        debugPrint('[Courses.login] $traceLine');
      }
      DiagnosticLogService.instance.record(
        level: isHttpRedirectStatus(response.statusCode)
            ? CelechronLogLevel.debug
            : CelechronLogLevel.info,
        module: '学在浙大登录',
        operation: 'redirectHop',
        requestUri: current,
        statusCode: response.statusCode,
        contentType:
            response.headers.value(HttpHeaders.contentTypeHeader) ?? '<缺失>',
        location: location,
        message:
            'hop=$redirectCount；响应Cookie名称=${cookieNames(responseCookies)}；'
            '已取得session=${_session != null ? '是' : '否'}',
      );

      // 先处理重定向。
      // 关键：必须真正访问 redirectTarget，不能看到下一跳回到 courses
      // 就提前返回登录成功。
      if (isHttpRedirectStatus(response.statusCode)) {
        if (location == null || location.trim().isEmpty) {
          throw ExceptionWithMessage(
            '学在浙大登录：HTTP ${response.statusCode} 跳转但缺少 Location',
            details: redirectTrace.join('\n'),
          );
        }

        current = redirectTarget!;
        continue;
      }

      final successStatus = response.statusCode >= HttpStatus.ok &&
          response.statusCode < HttpStatus.multipleChoices;

      // Courses 现网登录链会返回 HTTP 200 meta-refresh，它仍是中间跳转。
      final metaRefresh =
          successStatus ? coursesMetaRefreshTarget(body, current) : null;
      if (metaRefresh != null) {
        redirectTrace.add(
          'hop=$redirectCount；HTTP 200 meta-refresh='
          '${sanitizedRequestUri(metaRefresh)}',
        );
        current = metaRefresh;
        continue;
      }

      final sessionCanAccessTodo =
          cookiesFor(_todoUri).any((cookie) => cookie.name == 'session');

      // 只有真正完成所有重定向，并成功访问 courses 页面后，
      // 才认定业务登录成功。
      if (successStatus &&
          current.host == 'courses.zju.edu.cn' &&
          _session != null &&
          sessionCanAccessTodo) {
        return true;
      }

      final terminalIsAuthenticationPage =
          (current.host == 'zjuam.zju.edu.cn' &&
                  current.path.startsWith('/cas/login')) ||
              current.host == 'identity.zju.edu.cn';
      if (response.statusCode == HttpStatus.unauthorized ||
          response.statusCode == HttpStatus.forbidden ||
          (successStatus && terminalIsAuthenticationPage)) {
        throw AuthenticationExpiredException(
          '学在浙大登录态失效；HTTP ${response.statusCode}',
          details: [
            ...redirectTrace,
            '响应摘要：${responseSummary(body)}',
          ].join('\n'),
        );
      }

      throw ExceptionWithMessage(
        '学在浙大登录失败；HTTP ${response.statusCode}',
        details: [
          ...redirectTrace,
          'Content-Type：'
              '${response.headers.value(HttpHeaders.contentTypeHeader) ?? '<缺失>'}',
          '响应摘要：${responseSummary(body)}',
        ].join('\n'),
      );
    }

    throw ExceptionWithMessage(
      '学在浙大登录失败：重定向次数过多',
      details: redirectTrace.join('\n'),
    );
  }

  void logout() {
    _session = null;
    _iPlanetDirectoryPro = null;
  }

  /// 查询某门课程在“学在浙大”(courses.zju.edu.cn) 上的所有课件与作业附件列表
  ///
  /// 参考开源项目：
  /// - PeiPei233/zju-learning-assistant
  /// - 8eoyw/zju-learning-cli
  /// - iamNCJ/ZJU-Tronclass-Courseware-Downloader
  static Future<List<CoursewareItem>> fetchCoursewareList(
    HttpClient httpClient, {
    required String courseName,
    String? courseCode,
  }) async {
    var session = await ensureSession(httpClient);
    if (session == null) {
      return const [];
    }

    var tcCourseIds = await _resolveTronClassCourseIds(
      httpClient,
      session,
      courseName: courseName,
      courseCode: courseCode,
    );
    if (tcCourseIds.isEmpty) {
      // 若缓存 session 可能已过期，强制重登后再解析一次课程 ID
      final refreshed = await ensureSession(httpClient, forceRefresh: true);
      if (refreshed != null && refreshed.value != session.value) {
        session = refreshed;
        tcCourseIds = await _resolveTronClassCourseIds(
          httpClient,
          session,
          courseName: courseName,
          courseCode: courseCode,
        );
      }
    }
    if (tcCourseIds.isEmpty) {
      return const [];
    }

    final results = <CoursewareItem>[];
    final seenKeys = <String>{};
    var sessionRefreshed = false;

    void absorbUploadsFromActivity(
      Map<String, dynamic> act, {
      required String defaultSection,
    }) {
      final actId = (asDouble(act['id']) ?? 0).toInt();
      final actType =
          (asString(act['type']) ?? asString(act['activity_type']) ?? '')
              .trim();
      final actTitle = (asString(act['title']) ?? defaultSection).trim();
      final uploadLists = <List<dynamic>>[
        asDynamicList(act['uploads']) ?? const [],
        asDynamicList(act['attachments']) ?? const [],
        asDynamicList(asStringMap(act['data'])?['uploads']) ?? const [],
      ];
      for (final uploads in uploadLists) {
        for (final rawUp in uploads) {
          final up = asStringMap(rawUp);
          if (up == null) continue;
          final uploadId = (asDouble(up['id']) ?? 0).toInt();
          final refId = (asDouble(up['reference_id']) ?? 0).toInt();
          final name = (asString(up['name']) ?? '').trim();
          final size = (asDouble(up['size']) ?? 0).toInt();
          final rawFallbackUrl =
              asString(up['download_url']) ?? asString(up['url']);
          if (name.isEmpty ||
              (uploadId <= 0 &&
                  refId <= 0 &&
                  (rawFallbackUrl == null || rawFallbackUrl.trim().isEmpty))) {
            continue;
          }
          final key = '${uploadId}_${refId}_$name';
          if (seenKeys.add(key)) {
            results.add(CoursewareItem(
              name: name,
              sectionTitle: actTitle.isNotEmpty ? actTitle : '课程资料',
              sizeBytes: size,
              uploadId: uploadId,
              referenceId: refId,
              activityId: actId,
              activityType: actType,
              fallbackUrl: rawFallbackUrl?.trim(),
              source: '学在浙大',
            ));
          }
        }
      }
    }

    Future<Map<String, dynamic>?> fetchJsonWithRefresh(Uri uri) async {
      for (var attempt = 0; attempt < 2; attempt++) {
        final req = await httpClient.getUrl(uri).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        req.followRedirects = false;
        req.cookies.add(session!);
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        final resp = await req.close().timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        if (resp.statusCode == HttpStatus.unauthorized ||
            resp.statusCode == HttpStatus.found ||
            resp.statusCode == HttpStatus.forbidden) {
          await resp.drain();
          if (!sessionRefreshed) {
            sessionRefreshed = true;
            final refreshed =
                await ensureSession(httpClient, forceRefresh: true);
            if (refreshed != null) {
              session = refreshed;
              continue;
            }
          }
          return null;
        }
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain();
          return null;
        }
        final body = await readResponseBody(resp, context: '学在浙大课件列表');
        return decodeJsonMap(body, context: '学在浙大课件列表');
      }
      return null;
    }

    for (final tcId in tcCourseIds) {
      try {
        final actUri = Uri.parse(
            'https://courses.zju.edu.cn/api/courses/$tcId/activities');
        final json = await fetchJsonWithRefresh(actUri);
        if (json != null) {
          final actList = asDynamicList(json['activities']) ?? const [];
          for (final rawAct in actList) {
            final act = asStringMap(rawAct);
            if (act != null) {
              absorbUploadsFromActivity(act, defaultSection: '课程资料');
            }
          }
        }
      } catch (e) {
        debugPrint('fetchCoursewareList (activities/$tcId) error: $e');
      }

      for (var page = 1; page <= 5; page++) {
        try {
          final hwUri = Uri.parse(
              'https://courses.zju.edu.cn/api/courses/$tcId/homework-activities?page=$page&page_size=100&reloadPage=false');
          final json = await fetchJsonWithRefresh(hwUri);
          if (json == null) break;
          final hwList = asDynamicList(json['homework_activities']) ?? const [];
          for (final rawAct in hwList) {
            final act = asStringMap(rawAct);
            if (act != null) {
              absorbUploadsFromActivity(act, defaultSection: '作业附件');
            }
          }
          final totalPages = (asDouble(json['pages']) ?? 1).toInt();
          if (page >= totalPages || hwList.isEmpty) break;
        } catch (e) {
          debugPrint('fetchCoursewareList (homework/$tcId p=$page) error: $e');
          break;
        }
      }
    }

    return results;
  }

  static Future<List<int>> _resolveTronClassCourseIds(
    HttpClient httpClient,
    Cookie session, {
    required String courseName,
    String? courseCode,
  }) async {
    Future<List<int>> queryCoursesWithKeyword(String keyword) async {
      final uri = Uri.parse('https://courses.zju.edu.cn/api/my-courses');
      final codeMatches = <int>[];
      final nameMatches = <int>[];
      final normalizedTargetCode =
          (courseCode ?? '').replaceAll(RegExp(r'\s+'), '').toLowerCase();

      for (var page = 1; page <= 5; page++) {
        final req = await httpClient.postUrl(uri).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        req.followRedirects = false;
        req.cookies.add(session);
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        final payload = jsonEncode({
          'fields':
              'id,name,course_code,department(id,name),start_date,end_date,is_started,is_closed,academic_year_id,semester_id,credit,display_name,instructors(id,name)',
          'page': page,
          'page_size': 100,
          'conditions': {
            'status': ['ongoing', 'notStarted', 'closed'],
            'keyword': keyword,
            'classify_type': 'recently_started',
            'display_studio_list': false,
          },
          'showScorePassedStatus': false,
        });
        final payloadBytes = utf8.encode(payload);
        req.contentLength = payloadBytes.length;
        req.add(payloadBytes);

        final resp = await req.close().timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain();
          break;
        }
        final body = await readResponseBody(resp, context: '学在浙大我的课程');
        final json = decodeJsonMap(body, context: '学在浙大我的课程');
        final courses = asDynamicList(json['courses']) ?? const [];

        for (final raw in courses) {
          final c = asStringMap(raw);
          if (c == null) continue;
          final id = (asDouble(c['id']) ?? 0).toInt();
          if (id <= 0) continue;
          final cCode = (asString(c['course_code']) ?? '')
              .replaceAll(RegExp(r'\s+'), '')
              .toLowerCase();
          final cName =
              asString(c['name']) ?? asString(c['display_name']) ?? '';

          if (normalizedTargetCode.isNotEmpty &&
              cCode.isNotEmpty &&
              (cCode == normalizedTargetCode ||
                  cCode.contains(normalizedTargetCode) ||
                  normalizedTargetCode.contains(cCode))) {
            if (!codeMatches.contains(id)) codeMatches.add(id);
            continue;
          }
          if (courseName.trim().isNotEmpty &&
              cName.trim().isNotEmpty &&
              ZhiyunService.matchesCourseName(courseName, cName)) {
            if (!nameMatches.contains(id)) nameMatches.add(id);
          }
        }
        final totalPages = (asDouble(json['pages']) ?? 1).toInt();
        if (page >= totalPages || courses.isEmpty) break;
      }
      return codeMatches.isNotEmpty ? codeMatches : nameMatches;
    }

    try {
      var matchedIds = await queryCoursesWithKeyword('');
      if (matchedIds.isEmpty && courseName.trim().isNotEmpty) {
        matchedIds = await queryCoursesWithKeyword(courseName.trim());
      }
      return matchedIds;
    } catch (e) {
      debugPrint('_resolveTronClassCourseIds error: $e');
      return const [];
    }
  }

  static const Set<String> _homeworkOrQuizTypes = {
    'homework',
    'homework_activity',
    'quiz',
    'exam',
    'assessment',
    'test',
  };

  /// 从单页课程活动 / 作业列表 JSON 解析标准化 [Todo] 列表
  @visibleForTesting
  static List<Todo> parseCourseHomeworkActivities(
    Map<String, dynamic> json, {
    required String tcCourseId,
    required String courseName,
  }) {
    final result = <Todo>[];
    final seenIds = <String>{};

    void absorbList(List<dynamic> rawList, {required bool fromHomeworkApi}) {
      for (final raw in rawList) {
        final act = asStringMap(raw);
        if (act == null) continue;
        final aid = (act['id']?.toString() ?? '').trim();
        if (aid.isEmpty || !seenIds.add(aid)) continue;

        final rawType =
            (asString(act['type']) ?? asString(act['activity_type']) ?? '')
                .toLowerCase();
        final resolvedType =
            rawType.isEmpty && fromHomeworkApi ? 'homework' : rawType;
        if (!fromHomeworkApi && !_homeworkOrQuizTypes.contains(resolvedType)) {
          continue;
        }

        final title = asString(act['title'])?.trim();
        if (title == null || title.isEmpty) continue;

        final rawData = asStringMap(act['data']);
        final endTime = asString(act['end_time']) ??
            asString(act['deadline']) ??
            asString(rawData?['end_time']);
        final completeness =
            asString(act['completeness']) ?? asString(rawData?['completeness']);
        final scoreNum = (act['score'] as num?) ?? (rawData?['score'] as num?);
        final submittedAtStr = asString(act['submitted_at']) ??
            asString(rawData?['submitted_at']);
        final isSubmittedFlag = asBool(act['submitted']) == true ||
            asBool(act['is_submitted']) == true ||
            ((asDouble(act['submission_count']) ?? 0) > 0);

        result.add(Todo.fromJson({
          'id': aid,
          'title': title,
          'course_name': asString(act['course_name']) ?? courseName,
          'course_id': asString(act['course_id']) ?? tcCourseId,
          'end_time': endTime,
          'type': resolvedType.isEmpty ? 'homework' : resolvedType,
          'score': scoreNum,
          'completeness':
              completeness ?? (isSubmittedFlag ? 'full' : null),
          'submitted_at': submittedAtStr,
        }));
      }
    }

    absorbList(
      asDynamicList(json['homework_activities']) ?? const [],
      fromHomeworkApi: true,
    );
    absorbList(
      asDynamicList(json['activities']) ?? const [],
      fromHomeworkApi: false,
    );
    return result;
  }

  /// 合并多来源作业状态与阅读完成度，并按待完成置顶（DDL 升序）→ 逾期 → 已完成置底（DDL 降序）排序
  static List<Todo> mergeAndSortCourseHomeworks(
    Iterable<Todo> items, {
    Map<String, dynamic>? activityReadsJson,
    bool readLocalStatus = true,
  }) {
    final byId = <String, Todo>{};

    void absorbTodo(Todo source) {
      if (source.id.isEmpty) return;
      final existing = byId[source.id];
      if (existing == null) {
        byId[source.id] = source;
        return;
      }
      if ((existing.name.isEmpty || existing.name == '未命名作业') &&
          source.name.isNotEmpty) {
        existing.name = source.name;
      }
      existing.endTime ??= source.endTime;
      if (existing.courseId.isEmpty && source.courseId.isNotEmpty) {
        existing.courseId = source.courseId;
      }
      if ((existing.type == null || existing.type!.isEmpty) &&
          source.type != null &&
          source.type!.isNotEmpty) {
        existing.type = source.type;
      }
      existing.score ??= source.score;
      existing.submittedAt ??= source.submittedAt;
      if (source.completeness == 'full' || !existing.isSubmitted) {
        if (source.completeness != null && source.completeness!.isNotEmpty) {
          existing.completeness = source.completeness;
        }
        if (source.isSubmitted) {
          existing.submissionStatus = source.submissionStatus;
        }
      }
    }

    for (final item in items) {
      absorbTodo(item);
    }

    // 应用 activity-reads-for-user 中的真实提交/评分数据
    final rawReads = asDynamicList(activityReadsJson?['activity_reads']);
    if (rawReads != null) {
      for (final item in rawReads) {
        final m = asStringMap(item);
        if (m == null) continue;
        final aid = (m['activity_id']?.toString() ?? '').trim();
        final target = byId[aid];
        if (target == null) continue;

        final completeness = asString(m['completeness']) ?? '';
        final subData = asStringMap(m['data']);
        final score = (subData?['score'] as num?)?.toDouble();
        final submittedAt =
            DateTime.tryParse(asString(subData?['submitted_at']) ?? '');
        final isDraft = asBool(subData?['is_draft']) ?? false;
        final isSubmitted =
            (score != null) || (completeness == 'full' && !isDraft);

        target.completeness = isSubmitted
            ? 'full'
            : (completeness == 'full' ? 'incomplete' : completeness);
        if (score != null) target.score = score;
        if (submittedAt != null && isSubmitted) {
          target.submittedAt = submittedAt;
        }
        if (score != null) {
          target.submissionStatus = HomeworkSubmissionStatus.graded;
        } else if (isSubmitted) {
          target.submissionStatus = HomeworkSubmissionStatus.submitted;
        } else {
          target.submissionStatus = HomeworkSubmissionStatus.unsubmitted;
        }

        if (readLocalStatus) {
          TodoTaskSync.recordHomeworkStatus(
            aid,
            completeness: target.completeness,
            score: score,
            submittedAt: isSubmitted ? submittedAt : null,
            clearIfIncomplete: !isSubmitted,
            isQuiz: target.isQuiz ? true : null,
          );
        }
      }
    }

    // 与本地实时提交记录合并
    if (readLocalStatus) {
      for (final target in byId.values) {
        final recorded = TodoTaskSync.getHomeworkStatus(target.id);
        if (recorded == null) continue;
        final recScore = (recorded['score'] as num?)?.toDouble();
        final recComp = recorded['completeness']?.toString();
        final recTime =
            DateTime.tryParse(recorded['submitted_at']?.toString() ?? '');
        if (recScore != null) {
          target.score = recScore;
          target.submissionStatus = HomeworkSubmissionStatus.graded;
        } else if (recComp == 'full') {
          target.completeness = 'full';
          target.submissionStatus = HomeworkSubmissionStatus.submitted;
          if (recTime != null) target.submittedAt ??= recTime;
        } else if (recComp != null && recComp.isNotEmpty) {
          target.completeness = recComp;
          if (!target.isGraded) {
            target.submissionStatus = HomeworkSubmissionStatus.unsubmitted;
          }
        }
      }
    }

    final sorted = byId.values.toList();
    sorted.sort((a, b) {
      int bucket(Todo t) {
        switch (t.effectiveStatus) {
          case HomeworkSubmissionStatus.unsubmitted:
            return 0; // 待提交且未截止优先
          case HomeworkSubmissionStatus.overdue:
            return 1; // 逾期未提交次之
          case HomeworkSubmissionStatus.submitted:
          case HomeworkSubmissionStatus.graded:
            return 2; // 已提交/已批改置后
        }
      }

      final ba = bucket(a);
      final bb = bucket(b);
      if (ba != bb) return ba.compareTo(bb);

      final ea = a.endTime;
      final eb = b.endTime;
      if (ea != null && eb != null) {
        // 未提交的按截止时间升序（最紧迫在最前）；已提交/逾期按时间倒序（最近在最前）
        return ba == 0 ? ea.compareTo(eb) : eb.compareTo(ea);
      }
      if (ea != null) return -1;
      if (eb != null) return 1;
      return b.id.compareTo(a.id);
    });

    return sorted;
  }

  /// 查询指定课程在“学在浙大”中的**全部作业与测验**（涵盖待提交、已提交、已批改与历史已截止活动）
  static Future<List<Todo>> fetchCourseHomeworks(
    HttpClient httpClient, {
    required String courseName,
    String? courseCode,
  }) async {
    final session = await ensureSession(httpClient);
    if (session == null) {
      return const [];
    }

    final tcCourseIds = await _resolveTronClassCourseIds(
      httpClient,
      session,
      courseName: courseName,
      courseCode: courseCode,
    );
    if (tcCourseIds.isEmpty) {
      return const [];
    }

    final collected = <Todo>[];
    final combinedReads = <dynamic>[];

    for (final tcId in tcCourseIds) {
      final cidStr = tcId.toString();

      // 1. 分页抓取 /homework-activities（包含历史及已完成作业）
      for (int page = 1; page <= 5; page++) {
        try {
          final uri = Uri.parse(
              'https://courses.zju.edu.cn/api/courses/$tcId/homework-activities?page=$page&page_size=100&reloadPage=false');
          final req = await httpClient.getUrl(uri).timeout(
                const Duration(seconds: 10),
                onTimeout: () => throw requestTimeout(),
              );
          req.cookies.add(session);
          req.headers.set(HttpHeaders.acceptHeader, 'application/json');
          final resp = await req.close().timeout(
                const Duration(seconds: 10),
                onTimeout: () => throw requestTimeout(),
              );
          if (resp.statusCode != HttpStatus.ok) break;
          final body = await readResponseBody(resp, context: '课程作业列表接口');
          final json = decodeJsonMap(body, context: '课程作业列表');
          final parsed = parseCourseHomeworkActivities(
            json,
            tcCourseId: cidStr,
            courseName: courseName,
          );
          collected.addAll(parsed);
          final totalPages = (asDouble(json['pages']) ?? 1).toInt();
          if (page >= totalPages || parsed.isEmpty) break;
        } catch (e) {
          debugPrint('fetchCourseHomeworks homework-activities page=$page error: $e');
          break;
        }
      }

      // 2. 补充抓取 /activities（涵盖在线小测、测验等活动）
      try {
        final actUri = Uri.parse(
            'https://courses.zju.edu.cn/api/courses/$tcId/activities');
        final req = await httpClient.getUrl(actUri).timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        req.cookies.add(session);
        req.headers.set(HttpHeaders.acceptHeader, 'application/json');
        final resp = await req.close().timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw requestTimeout(),
            );
        if (resp.statusCode == HttpStatus.ok) {
          final body = await readResponseBody(resp, context: '课程活动列表接口');
          final json = decodeJsonMap(body, context: '课程活动列表');
          collected.addAll(parseCourseHomeworkActivities(
            json,
            tcCourseId: cidStr,
            courseName: courseName,
          ));
        }
      } catch (e) {
        debugPrint('fetchCourseHomeworks activities error: $e');
      }

      // 3. 拉取完成度与打分详情
      final reads = await fetchActivityReadsForCourse(
        httpClient,
        cidStr,
        sessionCookie: session,
      );
      final readList = asDynamicList(reads?['activity_reads']);
      if (readList != null) {
        combinedReads.addAll(readList);
      }
    }

    return mergeAndSortCourseHomeworks(
      collected,
      activityReadsJson: {'activity_reads': combinedReads},
      readLocalStatus: true,
    );
  }

  /// 检查目录路径是否允许直接通过 POSIX File API 创建与写入（排除 content:// / file:// 及无权限目录）
  static Future<bool> isDirectoryDirectlyWritable(String saveDir) async {
    final trimmed = saveDir.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('content://') ||
        trimmed.startsWith('file://')) {
      return false;
    }
    try {
      final dir = Directory(trimmed);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final probe = File(
          '${dir.path}/.celechron_probe_${DateTime.now().microsecondsSinceEpoch}');
      await probe.writeAsBytes(const [], flush: true);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 将 HTTP 响应流保存到目标目录；当目标为原生选择器返回的 URI 或受限目录时自动通过临时文件中转原生拷贝
  static Future<String?> saveHttpResponseToDirectory(
    Stream<List<int>> resp, {
    required String saveDir,
    required String fileName,
    String? mimeType,
    bool? directWritable,
    Future<String?> Function(
      String sourcePath,
      String targetDir,
      String fileName, {
      String? mimeType,
    })? nativeCopyToDir,
  }) async {
    final canWriteDirect =
        directWritable ?? await isDirectoryDirectlyWritable(saveDir);
    if (canWriteDirect) {
      final dir = Directory(saveDir);
      final targetFile = File('${dir.path}/$fileName');
      final sink = targetFile.openWrite();
      await resp.pipe(sink);
      await sink.flush();
      await sink.close();
      if (await targetFile.exists() && await targetFile.length() > 0) {
        return targetFile.path;
      }
      return null;
    }

    if (nativeCopyToDir == null) {
      await resp.drain();
      return null;
    }

    final tempFile = File(
        '${Directory.systemTemp.path}/celechron_dl_${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      final sink = tempFile.openWrite();
      await resp.pipe(sink);
      await sink.flush();
      await sink.close();
      if (!await tempFile.exists() || await tempFile.length() == 0) {
        return null;
      }
      return await nativeCopyToDir(
        tempFile.path,
        saveDir,
        fileName,
        mimeType: mimeType,
      );
    } finally {
      try {
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      } catch (_) {}
    }
  }

  /// 下载课件或附件到本地指定目录（兼容参考下载、原始下载、refer_id 排程原档与仅预览 PDF 提取，并在会话失效时自动重登）
  static Future<String?> downloadCoursewareFile(
    HttpClient httpClient, {
    required CoursewareItem item,
    required String saveDir,
    Future<String?> Function(
      String sourcePath,
      String targetDir,
      String fileName, {
      String? mimeType,
    })? nativeCopyToDir,
    void Function(String resolvedFileName)? onResolvedFileName,
  }) async {
    final directWritable = await isDirectoryDirectlyWritable(saveDir);
    if (!directWritable && nativeCopyToDir == null) {
      return null;
    }

    final safeName = sanitizeDownloadFileName(item.name) ?? 'courseware_file';
    final coursesBase = Uri.parse('https://courses.zju.edu.cn/');
    var session = await ensureSession(httpClient);
    var sessionRefreshed = false;

    String? referParamsQuery() {
      if (item.activityId <= 0 || item.activityType == 'exam') return null;
      final referType = item.activityType == 'classroom'
          ? 'classroom_activity'
          : 'learning_activity';
      return 'refer_id=${item.activityId}&refer_type=$referType';
    }

    Uri? normalizeUrl(String? raw, {Uri? base}) {
      if (raw == null || raw.trim().isEmpty) return null;
      try {
        final resolved = (base ?? coursesBase).resolve(raw.trim());
        return _upgradeZjuHttps(resolved);
      } catch (_) {
        return null;
      }
    }

    final effectiveRefId =
        item.referenceId > 0 ? item.referenceId : item.uploadId;
    final referQuery = referParamsQuery();

    List<(Uri uri, bool isPreviewPdf)> buildDirectCandidates() {
      final list = <(Uri, bool)>[];
      final seen = <String>{};
      void add(Uri? uri, {bool isPreview = false}) {
        if (uri == null) return;
        if (seen.add(uri.toString())) {
          list.add((uri, isPreview));
        }
      }

      add(normalizeUrl(item.directUrl));
      add(normalizeUrl(item.fallbackUrl));
      if (effectiveRefId > 0) {
        add(Uri.parse(
            'https://courses.zju.edu.cn/api/uploads/reference/$effectiveRefId/blob'));
        if (referQuery != null) {
          add(Uri.parse(
              'https://courses.zju.edu.cn/api/uploads/reference/$effectiveRefId/blob?$referQuery'));
        }
      }
      if (item.uploadId > 0) {
        add(Uri.parse(
            'https://courses.zju.edu.cn/api/uploads/${item.uploadId}/blob'));
        if (referQuery != null) {
          add(Uri.parse(
              'https://courses.zju.edu.cn/api/uploads/${item.uploadId}/blob?$referQuery'));
        }
      }
      return list;
    }

    Future<List<(Uri uri, bool isPreviewPdf)>> fetchPreviewCandidates() async {
      final urls = <(Uri, bool)>[];
      final seen = <String>{};
      final docIds = <int>{
        if (effectiveRefId > 0) effectiveRefId,
        if (item.uploadId > 0) item.uploadId,
      };
      final previewEndpoints = <Uri>[
        for (final docId in docIds) ...[
          Uri.parse(
              'https://courses.zju.edu.cn/api/uploads/reference/document/$docId/url?preview=true'),
          if (referQuery != null)
            Uri.parse(
                'https://courses.zju.edu.cn/api/uploads/reference/document/$docId/url?preview=true&$referQuery'),
        ],
        if (item.uploadId > 0)
          Uri.parse(
              'https://courses.zju.edu.cn/api/uploads/document/${item.uploadId}/url?preview=true'),
      ];
      for (final previewUri in previewEndpoints) {
        try {
          final req = await httpClient
              .getUrl(previewUri)
              .timeout(const Duration(seconds: 8));
          req.followRedirects = false;
          if (session != null) req.cookies.add(session!);
          req.headers.set(HttpHeaders.acceptHeader, 'application/json');
          req.headers.set(HttpHeaders.refererHeader, 'https://courses.zju.edu.cn/');
          final resp = await req.close().timeout(const Duration(seconds: 8));
          if ((resp.statusCode == HttpStatus.unauthorized ||
                  resp.statusCode == HttpStatus.found) &&
              !sessionRefreshed) {
            await resp.drain();
            sessionRefreshed = true;
            final refreshed =
                await ensureSession(httpClient, forceRefresh: true);
            if (refreshed != null) {
              session = refreshed;
              final retryReq = await httpClient
                  .getUrl(previewUri)
                  .timeout(const Duration(seconds: 8));
              retryReq.followRedirects = false;
              retryReq.cookies.add(session!);
              retryReq.headers.set(HttpHeaders.acceptHeader, 'application/json');
              retryReq.headers
                  .set(HttpHeaders.refererHeader, 'https://courses.zju.edu.cn/');
              final retryResp =
                  await retryReq.close().timeout(const Duration(seconds: 8));
              if (retryResp.statusCode == HttpStatus.ok) {
                final body =
                    await readResponseBody(retryResp, context: '学在浙大课件预览链接');
                final json = decodeJsonMap(body, context: '学在浙大课件预览链接');
                final signedUrl = asString(json['url']) ??
                    asString(json['pdf_url']) ??
                    asString(json['origin_url']) ??
                    asString(asStringMap(json['data'])?['url']);
                final normalized = normalizeUrl(signedUrl, base: previewUri);
                if (normalized != null && seen.add(normalized.toString())) {
                  urls.add((normalized, true));
                  break;
                }
              } else {
                await retryResp.drain();
              }
            }
            continue;
          }
          if (resp.statusCode == HttpStatus.ok) {
            final body = await readResponseBody(resp, context: '学在浙大课件预览链接');
            final json = decodeJsonMap(body, context: '学在浙大课件预览链接');
            final signedUrl = asString(json['url']) ??
                asString(json['pdf_url']) ??
                asString(json['origin_url']) ??
                asString(asStringMap(json['data'])?['url']);
            final normalized = normalizeUrl(signedUrl, base: previewUri);
            if (normalized != null && seen.add(normalized.toString())) {
              urls.add((normalized, true));
              break;
            }
          } else {
            await resp.drain();
          }
        } catch (_) {}
      }
      return urls;
    }

    String resolveTargetFileName(String contentType, bool isPreviewFallback) {
      final cleanContentType = contentType.split(';').first.trim().toLowerCase();
      final lowerName = safeName.toLowerCase();
      if (isPreviewFallback &&
          cleanContentType.contains('pdf') &&
          !lowerName.endsWith('.pdf')) {
        final dotIdx = safeName.lastIndexOf('.');
        final base = dotIdx > 0 ? safeName.substring(0, dotIdx) : safeName;
        return sanitizeDownloadFileName('${base}_预览.pdf') ?? '$base.pdf';
      }
      return safeName;
    }

    Future<(String? saved, bool authExpired)> tryDownloadCandidate(
      Uri startUri, {
      required bool isPreviewFallback,
    }) async {
      var currentUri = _upgradeZjuHttps(startUri);
      final redirectCookies = <String, Cookie>{};
      final zhiyunToken = ZhiyunService.getCachedZhiyunToken();

      for (int hop = 0; hop < 8; hop++) {
        final req = await httpClient
            .getUrl(currentUri)
            .timeout(const Duration(seconds: 15));
        req.followRedirects = false;
        final host = currentUri.host.toLowerCase();
        if (host.contains('classroom.zju.edu.cn') ||
            host.contains('cmc.zju.edu.cn')) {
          req.headers.set(HttpHeaders.refererHeader, 'https://classroom.zju.edu.cn/');
          req.headers.set('Origin', 'https://classroom.zju.edu.cn');
          if (zhiyunToken != null && zhiyunToken.isNotEmpty) {
            req.headers.set('Authorization', 'Bearer $zhiyunToken');
          }
        } else if (host == 'zju.edu.cn' || host.endsWith('.zju.edu.cn')) {
          req.headers.set(HttpHeaders.refererHeader, 'https://courses.zju.edu.cn/');
          if (session != null) {
            req.cookies.add(session!);
          }
        }
        for (final c in redirectCookies.values) {
          req.cookies.add(c);
        }

        final resp = await req.close().timeout(const Duration(seconds: 30));
        for (final c in resp.cookies) {
          redirectCookies[c.name] = c;
        }

        if (resp.isRedirect ||
            resp.statusCode == HttpStatus.movedPermanently ||
            resp.statusCode == HttpStatus.found ||
            resp.statusCode == HttpStatus.seeOther ||
            resp.statusCode == HttpStatus.temporaryRedirect ||
            resp.statusCode == HttpStatus.permanentRedirect) {
          final loc = resp.headers.value(HttpHeaders.locationHeader);
          await resp.drain();
          if (loc != null && loc.isNotEmpty) {
            final nextUri = _upgradeZjuHttps(currentUri.resolve(loc));
            final nextHost = nextUri.host.toLowerCase();
            if (nextHost == 'zjuam.zju.edu.cn' ||
                nextHost == 'identity.zju.edu.cn') {
              return (null, true);
            }
            currentUri = nextUri;
            continue;
          }
          break;
        }

        if (resp.statusCode == HttpStatus.unauthorized) {
          await resp.drain();
          return (null, true);
        }

        if (resp.statusCode == HttpStatus.ok ||
            resp.statusCode == HttpStatus.partialContent) {
          final contentType =
              resp.headers.value(HttpHeaders.contentTypeHeader) ?? '';
          final lowerCt = contentType.toLowerCase();
          final lowerSafe = safeName.toLowerCase();
          if (lowerCt.contains('text/html') && !lowerSafe.endsWith('.html')) {
            await resp.drain();
            return (null, host.endsWith('.zju.edu.cn'));
          }
          if (lowerCt.contains('application/json') &&
              !lowerSafe.endsWith('.json')) {
            await resp.drain();
            break;
          }
          final finalFileName =
              resolveTargetFileName(contentType, isPreviewFallback);
          onResolvedFileName?.call(finalFileName);
          final saved = await saveHttpResponseToDirectory(
            resp,
            saveDir: saveDir,
            fileName: finalFileName,
            mimeType: contentType.split(';').first.trim(),
            directWritable: directWritable,
            nativeCopyToDir: nativeCopyToDir,
          );
          if (saved != null && saved.isNotEmpty) {
            return (saved, false);
          }
        } else {
          await resp.drain();
        }
        break;
      }
      return (null, false);
    }

    Future<String?> runPass(List<(Uri, bool)> candidates) async {
      var sawAuthExpired = false;
      for (final (uri, isPreview) in candidates) {
        try {
          final (saved, authExpired) =
              await tryDownloadCandidate(uri, isPreviewFallback: isPreview);
          if (saved != null && saved.isNotEmpty) {
            return saved;
          }
          if (authExpired) sawAuthExpired = true;
        } catch (e) {
          debugPrint('downloadCoursewareFile candidate ($uri) failed: $e');
        }
      }
      if (sawAuthExpired && !sessionRefreshed) {
        sessionRefreshed = true;
        final refreshed = await ensureSession(httpClient, forceRefresh: true);
        if (refreshed != null) {
          session = refreshed;
          for (final (uri, isPreview) in candidates) {
            try {
              final (saved, _) =
                  await tryDownloadCandidate(uri, isPreviewFallback: isPreview);
              if (saved != null && saved.isNotEmpty) {
                return saved;
              }
            } catch (e) {
              debugPrint(
                  'downloadCoursewareFile retry candidate ($uri) failed: $e');
            }
          }
        }
      }
      return null;
    }

    final directCandidates = buildDirectCandidates();
    final directSaved = await runPass(directCandidates);
    if (directSaved != null) return directSaved;

    if (effectiveRefId > 0 || item.uploadId > 0) {
      final previewCandidates = await fetchPreviewCandidates();
      if (previewCandidates.isNotEmpty) {
        final previewSaved = await runPass(previewCandidates);
        if (previewSaved != null) return previewSaved;
      }
    }

    return null;
  }
}

class CoursewareItem {
  final String name;
  final String sectionTitle;
  final int sizeBytes;
  final int uploadId;
  final int referenceId;
  final int activityId;
  final String activityType;
  final String? fallbackUrl;
  final String? directUrl;
  final String source;

  const CoursewareItem({
    required this.name,
    required this.sectionTitle,
    required this.sizeBytes,
    this.uploadId = 0,
    this.referenceId = 0,
    this.activityId = 0,
    this.activityType = '',
    this.fallbackUrl,
    this.directUrl,
    this.source = '学在浙大',
  });

  String get formattedSize {
    if (sizeBytes <= 0) return source;
    if (sizeBytes < 1024) return '$sizeBytes B · $source';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(1)} KB · $source';
    }
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB · $source';
  }
}

class _CachedTodos {
  final List<Todo> todos;
  final bool used;
  final String? cachedAt;

  const _CachedTodos(this.todos, this.used, {this.cachedAt});
}
