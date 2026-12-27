import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher_string.dart';

import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/http/zjuServices/courses.dart';
import 'package:celechron/http/zjuServices/network_defense.dart';
import 'package:celechron/services/homework_image_cache.dart';

class HorizontalFractionClipper extends CustomClipper<Rect> {
  final double fraction;

  HorizontalFractionClipper(this.fraction);

  @override
  Rect getClip(Size size) {
    final width = (size.width * fraction.clamp(0.0, 1.0));
    return Rect.fromLTWH(0, 0, width, size.height);
  }

  @override
  bool shouldReclip(covariant HorizontalFractionClipper oldClipper) {
    return oldClipper.fraction != fraction;
  }
}

abstract class HomeworkDescriptionSegment {}

class TextDescriptionSegment extends HomeworkDescriptionSegment {
  final String text;
  TextDescriptionSegment(this.text);
}

class ImageDescriptionSegment extends HomeworkDescriptionSegment {
  final String src;
  final String? alt;
  ImageDescriptionSegment({required this.src, this.alt});
}

/// 支持 TronClass 会话鉴权、防重定向拦截与 LRU 内存缓存的图片组件。
class CoursesNetworkImage extends StatefulWidget {
  final String url;
  final String? alt;

  const CoursesNetworkImage({super.key, required this.url, this.alt});

  @override
  State<CoursesNetworkImage> createState() => _CoursesNetworkImageState();
}

class _CoursesNetworkImageState extends State<CoursesNetworkImage> {
  Uint8List? _bytes;
  bool _isLoading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadImage();
  }

  @override
  void didUpdateWidget(covariant CoursesNetworkImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _loadImage();
    }
  }

  Future<void> _loadImage() async {
    final rawUrl = widget.url.trim();
    if (rawUrl.isEmpty) {
      setState(() => _error = '图片地址为空');
      return;
    }

    if (rawUrl.startsWith('data:image')) {
      final comma = rawUrl.indexOf(',');
      if (comma != -1) {
        try {
          final data = base64Decode(rawUrl.substring(comma + 1));
          setState(() {
            _bytes = data;
            _isLoading = false;
            _error = null;
          });
          return;
        } catch (e) {
          debugPrint('CoursesNetworkImage base64 decode failed: $e');
          setState(() => _error = 'Base64 图片解析失败');
          return;
        }
      }
    }

    final cached = HomeworkImageCache.instance.get(rawUrl);
    if (cached != null) {
      setState(() {
        _bytes = cached;
        _isLoading = false;
        _error = null;
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _error = null;
    });

    final fullUrl = rawUrl.startsWith('http')
        ? rawUrl
        : 'https://courses.zju.edu.cn${rawUrl.startsWith('/') ? '' : '/'}$rawUrl';

    try {
      final result = await withZjuHttpClient(
        (client) async {
          var currentUri = Uri.parse(fullUrl);
          var session = Courses.cachedSession;
          if (session == null &&
              (currentUri.host.isEmpty ||
                  currentUri.host.endsWith('zju.edu.cn'))) {
            session = await Courses.ensureSession(client);
          }

          int redirects = 0;
          HttpClientResponse? response;
          while (redirects < 5) {
            final req = await client
                .getUrl(currentUri)
                .timeout(const Duration(seconds: 12));
            req.followRedirects = false;
            if (session != null &&
                (currentUri.host == 'courses.zju.edu.cn' ||
                    currentUri.host.endsWith('.zju.edu.cn'))) {
              req.cookies.add(session);
            }
            response = await req.close().timeout(const Duration(seconds: 12));
            if (response.isRedirect) {
              final loc = response.headers.value(HttpHeaders.locationHeader);
              if (loc != null && loc.isNotEmpty) {
                currentUri = currentUri.resolve(loc);
                redirects++;
                continue;
              }
            }
            break;
          }

          if (response != null && response.statusCode == HttpStatus.ok) {
            final data = await consolidateHttpClientResponseBytes(response);
            return (data: data, status: response.statusCode);
          }
          return (data: null, status: response?.statusCode ?? 0);
        },
        connectionTimeout: const Duration(seconds: 10),
      );

      if (result.data != null) {
        HomeworkImageCache.instance.put(rawUrl, result.data!);
        if (mounted) {
          setState(() {
            _bytes = result.data;
            _isLoading = false;
            _error = null;
          });
        }
      } else if (mounted) {
        setState(() {
          _isLoading = false;
          _error = '图片加载失败 (HTTP ${result.status})';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _error = '网络错误: $e';
        });
      }
    }
  }

  void _openViewer() {
    if (_bytes == null && (_error != null || _isLoading)) return;
    Navigator.of(context).push(
      AelPageRoute(
        builder: (ctx) => CoursesImageViewerPage(
          imageBytes: _bytes,
          imageUrl: widget.url,
          title: widget.alt?.isNotEmpty == true ? widget.alt! : '作业说明插图',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = AelTheme.colorsOf(context);
    if (_isLoading) {
      return Container(
        height: 120,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: colors.tonalTileBg,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CupertinoActivityIndicator(radius: 12),
            const SizedBox(height: 8),
            Text(
              '正在加载说明插图...',
              style: TextStyle(fontSize: 12, color: colors.textSecondary),
            ),
          ],
        ),
      );
    }

    if (_error != null || _bytes == null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: colors.tonalTileBg,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(AelIcons.image, size: 20, color: colors.warning),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                widget.alt?.isNotEmpty == true
                    ? '${widget.alt} (图片加载失败)'
                    : (_error ?? '图片无法加载'),
                style: TextStyle(fontSize: 12, color: colors.textSecondary),
              ),
            ),
            AelChip(label: '重试', tone: AelChipTone.primary, onTap: _loadImage),
          ],
        ),
      );
    }

    return GestureDetector(
      onTap: _openViewer,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(
          alignment: Alignment.bottomRight,
          children: [
            Container(
              constraints: const BoxConstraints(maxHeight: 320),
              width: double.infinity,
              color: colors.tonalTileBg,
              child: Image.memory(_bytes!, fit: BoxFit.contain),
            ),
            Container(
              margin: const EdgeInsets.all(6),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: AelSemanticPalette.pureBlack.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(4),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    AelIcons.search,
                    color: AelSemanticPalette.pureWhite,
                    size: 12,
                  ),
                  SizedBox(width: 3),
                  Text(
                    '点击放大',
                    style: TextStyle(
                      color: AelSemanticPalette.pureWhite,
                      fontSize: 10,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 图片全屏查看器，支持多指手势缩放与拖拽查看。
class CoursesImageViewerPage extends StatefulWidget {
  final Uint8List? imageBytes;
  final String? imageUrl;
  final String title;

  const CoursesImageViewerPage({
    super.key,
    this.imageBytes,
    this.imageUrl,
    required this.title,
  });

  @override
  State<CoursesImageViewerPage> createState() => _CoursesImageViewerPageState();
}

class _CoursesImageViewerPageState extends State<CoursesImageViewerPage> {
  Uint8List? _bytes;
  bool _isLoading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _bytes = widget.imageBytes;
    if (_bytes == null &&
        widget.imageUrl != null &&
        widget.imageUrl!.isNotEmpty) {
      _fetchImage();
    }
  }

  Future<void> _fetchImage() async {
    final rawUrl = widget.imageUrl!.trim();
    final cached = HomeworkImageCache.instance.get(rawUrl);
    if (cached != null) {
      setState(() => _bytes = cached);
      return;
    }
    setState(() {
      _isLoading = true;
      _error = null;
    });

    final fullUrl = rawUrl.startsWith('http')
        ? rawUrl
        : 'https://courses.zju.edu.cn${rawUrl.startsWith('/') ? '' : '/'}$rawUrl';

    try {
      final result = await withZjuHttpClient(
        (client) async {
          var currentUri = Uri.parse(fullUrl);
          var session = Courses.cachedSession;
          if (session == null &&
              (currentUri.host.isEmpty ||
                  currentUri.host.endsWith('zju.edu.cn'))) {
            session = await Courses.ensureSession(client);
          }

          int redirects = 0;
          HttpClientResponse? response;
          while (redirects < 5) {
            final req = await client
                .getUrl(currentUri)
                .timeout(const Duration(seconds: 12));
            req.followRedirects = false;
            if (session != null &&
                (currentUri.host == 'courses.zju.edu.cn' ||
                    currentUri.host.endsWith('.zju.edu.cn'))) {
              req.cookies.add(session);
            }
            response = await req.close().timeout(const Duration(seconds: 12));
            if (response.isRedirect) {
              final loc = response.headers.value(HttpHeaders.locationHeader);
              if (loc != null && loc.isNotEmpty) {
                currentUri = currentUri.resolve(loc);
                redirects++;
                continue;
              }
            }
            break;
          }

          if (response != null && response.statusCode == HttpStatus.ok) {
            final data = await consolidateHttpClientResponseBytes(response);
            return (data: data, status: response.statusCode);
          }
          return (data: null, status: response?.statusCode ?? 0);
        },
        connectionTimeout: const Duration(seconds: 12),
      );

      if (result.data != null) {
        HomeworkImageCache.instance.put(rawUrl, result.data!);
        if (mounted) {
          setState(() {
            _bytes = result.data;
            _isLoading = false;
          });
        }
      } else if (mounted) {
        setState(() {
          _isLoading = false;
          _error = '图片加载失败 (HTTP ${result.status})';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final fullUrl = widget.imageUrl != null && widget.imageUrl!.isNotEmpty
        ? (widget.imageUrl!.startsWith('http')
              ? widget.imageUrl!
              : 'https://courses.zju.edu.cn${widget.imageUrl!.startsWith('/') ? '' : '/'}${widget.imageUrl!}')
        : null;

    final colors = AelTheme.colorsOf(context);
    return CupertinoPageScaffold(
      backgroundColor: AelSemanticPalette.pureBlack,
      navigationBar: CupertinoNavigationBar(
        transitionBetweenRoutes: false,
        automaticBackgroundVisibility: false,
        backgroundColor: AelSemanticPalette.pureBlack,
        middle: Text(
          widget.title,
          style: const TextStyle(
            color: AelSemanticPalette.pureWhite,
            fontSize: 16,
          ),
          overflow: TextOverflow.ellipsis,
        ),
        leading: Center(
          widthFactor: 1,
          child: AelCircleIconButton(
            icon: AelIcons.close,
            size: 32,
            iconSize: 16,
            backgroundColor: AelSemanticPalette.pureWhite.withValues(
              alpha: 0.16,
            ),
            iconColor: AelSemanticPalette.pureWhite,
            elevated: false,
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
        trailing: fullUrl != null
            ? Center(
                widthFactor: 1,
                child: AelCircleIconButton(
                  icon: AelIcons.compass,
                  size: 32,
                  iconSize: 16,
                  backgroundColor: AelSemanticPalette.pureWhite.withValues(
                    alpha: 0.16,
                  ),
                  iconColor: AelSemanticPalette.pureWhite,
                  elevated: false,
                  tooltip: '外部浏览器打开',
                  onPressed: () => launchUrlString(
                    fullUrl,
                    mode: LaunchMode.externalApplication,
                  ),
                ),
              )
            : null,
      ),
      child: SafeArea(
        child: Center(
          child: _isLoading
              ? const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CupertinoActivityIndicator(
                      radius: 14,
                      color: AelSemanticPalette.pureWhite,
                    ),
                    SizedBox(height: 12),
                    Text(
                      '正在加载完整图片...',
                      style: TextStyle(
                        color: AelSemanticPalette.pureWhite,
                        fontSize: 13,
                      ),
                    ),
                  ],
                )
              : _error != null
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(AelIcons.warning, color: colors.warning, size: 36),
                    const SizedBox(height: 10),
                    Text(
                      _error!,
                      style: const TextStyle(
                        color: AelSemanticPalette.pureWhite,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 12),
                    AelButton(label: '重试', onPressed: _fetchImage),
                  ],
                )
              : _bytes != null && _bytes!.isNotEmpty
              ? InteractiveViewer(
                  minScale: 0.5,
                  maxScale: 6.0,
                  child: Center(
                    child: Image.memory(_bytes!, fit: BoxFit.contain),
                  ),
                )
              : const Text(
                  '暂无图片数据',
                  style: TextStyle(color: AelSemanticPalette.pureWhite),
                ),
        ),
      ),
    );
  }
}
