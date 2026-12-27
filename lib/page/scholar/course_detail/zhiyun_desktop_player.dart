import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart'
    show
        Material,
        RoundSliderOverlayShape,
        RoundSliderThumbShape,
        Slider,
        SliderTheme,
        SliderThemeData,
        Tooltip;
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/services/desktop_stream_proxy.dart';
import 'package:celechron/services/desktop_window_service.dart';
import 'package:celechron/services/diagnostic_log_service.dart';
import 'package:celechron/services/zhiyun_service.dart';

/// 桌面端智云播放器控制器：用于与字幕/PPT 侧栏进行双向时间联动。
class ZhiyunDesktopPlayerController {
  Player? _player;
  final ValueNotifier<Duration> position = ValueNotifier<Duration>(
    Duration.zero,
  );
  /// 按秒节流的播放进度通知（最高 1Hz），用于字幕高亮等侧栏联动避免高频重建。
  final ValueNotifier<int> positionSeconds = ValueNotifier<int>(0);
  final ValueNotifier<Duration> duration = ValueNotifier<Duration>(
    Duration.zero,
  );
  final ValueNotifier<bool> playing = ValueNotifier<bool>(false);

  void _updatePosition(Duration pos) {
    if ((pos - position.value).abs() >= const Duration(milliseconds: 250) ||
        pos == Duration.zero) {
      position.value = pos;
    }
    final sec = pos.inSeconds;
    if (sec != positionSeconds.value) {
      positionSeconds.value = sec;
    }
  }

  void _attach(Player player) {
    _player = player;
  }

  void _detach(Player player) {
    if (_player == player) {
      _player = null;
    }
  }

  Future<void> pause() async {
    final p = _player;
    if (p != null && p.state.playing) {
      await p.pause();
    }
  }

  Future<void> seekTo(Duration target) async {
    final p = _player;
    if (p == null) return;
    final clamped = target.isNegative ? Duration.zero : target;
    await p.seek(clamped);
    position.value = clamped;
    positionSeconds.value = clamped.inSeconds;
    if (!p.state.playing) {
      await p.play();
    }
  }

  void dispose() {
    position.dispose();
    positionSeconds.dispose();
    duration.dispose();
    playing.dispose();
  }
}

/// 基于 `media_kit` (libmpv) 的桌面端原生智云直播/回放播放器。
///
/// 支持带鉴权 Cookie/Token 请求头、倍速切换、多机位线路切换、键盘快捷键（空格/左右快进）、
/// 应用内全屏播放与外部浏览器一键兜底。
class ZhiyunDesktopPlayer extends StatefulWidget {
  const ZhiyunDesktopPlayer({
    super.key,
    required this.url,
    required this.title,
    this.streams = const [],
    this.initialStreamIndex = 0,
    this.livingroomUrl,
    this.token,
    this.ssoCookie,
    this.zhiyunCookies,
    this.isLive = false,
    this.preferWeb = false,
    this.controller,
    this.onStreamChanged,
  });

  final String url;
  final String title;
  final List<Map<String, String>> streams;
  final int initialStreamIndex;
  final String? livingroomUrl;
  final String? token;
  final String? ssoCookie;
  final String? zhiyunCookies;
  final bool isLive;
  final bool preferWeb;
  final ZhiyunDesktopPlayerController? controller;
  final ValueChanged<int>? onStreamChanged;

  @override
  State<ZhiyunDesktopPlayer> createState() => _ZhiyunDesktopPlayerState();
}

class _ZhiyunDesktopPlayerState extends State<ZhiyunDesktopPlayer> {
  static const List<double> _speeds = [0.75, 1.0, 1.25, 1.5, 2.0];

  late final Player _player;
  late final VideoController _videoController;
  final DesktopStreamProxy _streamProxy = DesktopStreamProxy();
  final List<StreamSubscription<dynamic>> _subs = [];
  final FocusNode _focusNode = FocusNode();
  final ValueNotifier<Duration> _uiPosition = ValueNotifier<Duration>(
    Duration.zero,
  );
  final ValueNotifier<Duration> _uiDuration = ValueNotifier<Duration>(
    Duration.zero,
  );
  final ValueNotifier<double?> _draggingSeconds = ValueNotifier<double?>(null);

  late int _streamIndex;
  final Set<int> _attemptedStreamIndices = <int>{};
  int _openSeq = 0;
  double _speed = 1.0;
  final double _volume = 100.0;
  bool _muted = false;
  bool _buffering = true;
  bool _showControls = true;
  bool _expandedPlayerOpen = false;
  String? _errorText;
  Timer? _hideControlsTimer;
  Timer? _prepareWatchdogTimer;

  static VideoControllerConfiguration _buildVideoConfiguration() {
    if (Platform.isWindows) {
      // Windows 桌面端硬件解码链路：优先 D3D11 零拷贝，在 Qualcomm Adreno
      // (Windows ARM64) 等 D3D11VA 不支持 H.264 Baseline 的 GPU 上无缝启用
      // D3D12VA 硬解，避免回退 CPU 软解导致卡顿掉帧。
      return const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        hwdec: 'd3d11va,d3d12va-copy,d3d11va-copy,auto-safe',
      );
    }
    if (Platform.isMacOS) {
      return const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        hwdec: 'videotoolbox,auto-safe',
      );
    }
    if (Platform.isLinux) {
      return const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        hwdec: 'vaapi,vdpau,auto-safe',
      );
    }
    return const VideoControllerConfiguration(
      enableHardwareAcceleration: true,
      hwdec: 'auto-safe',
    );
  }

  @override
  void initState() {
    super.initState();
    _streamIndex = widget.initialStreamIndex.clamp(
      0,
      widget.streams.isEmpty ? 0 : widget.streams.length - 1,
    );
    _player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 64 * 1024 * 1024,
      ),
    );
    final platform = _player.platform;
    if (platform is NativePlayer) {
      unawaited(platform.setProperty('tls-verify', 'no'));
      unawaited(platform.setProperty('network-timeout', '15'));
      unawaited(platform.setProperty('ytdl', 'no'));
      unawaited(platform.setProperty('cache', 'yes'));
      unawaited(platform.setProperty('demuxer-max-bytes', '67108864'));
      unawaited(platform.setProperty('demuxer-readahead-secs', '20'));
    }
    _videoController = VideoController(
      _player,
      configuration: _buildVideoConfiguration(),
    );
    widget.controller?._attach(_player);

    _subs.add(
      _player.stream.playing.listen((v) {
        if (v) {
          _prepareWatchdogTimer?.cancel();
        }
        widget.controller?.playing.value = v;
        if (mounted) setState(() {});
      }),
    );
    _subs.add(
      _player.stream.buffering.listen((v) {
        if (mounted && _buffering != v) {
          setState(() => _buffering = v);
        }
      }),
    );
    _subs.add(
      _player.stream.position.listen((pos) {
        if (pos > Duration.zero) {
          _prepareWatchdogTimer?.cancel();
        }
        widget.controller?._updatePosition(pos);
        // 仅更新局部 ValueNotifier（约 4Hz 节流），避免每帧 setState 重建 Video 纹理树
        if (_draggingSeconds.value == null &&
            ((pos - _uiPosition.value).abs() >=
                    const Duration(milliseconds: 250) ||
                pos == Duration.zero)) {
          _uiPosition.value = pos;
        }
      }),
    );
    _subs.add(
      _player.stream.duration.listen((dur) {
        if (dur > Duration.zero) {
          _prepareWatchdogTimer?.cancel();
        }
        widget.controller?.duration.value = dur;
        if (dur != _uiDuration.value) {
          _uiDuration.value = dur;
        }
      }),
    );
    _subs.add(
      _player.stream.error.listen((err) {
        if (err.trim().isNotEmpty && mounted) {
          _handleStreamFailure(err.trim());
        }
      }),
    );

    if (!widget.preferWeb) {
      _attemptedStreamIndices.clear();
      unawaited(_openCurrentStream());
    } else {
      _buffering = false;
    }
  }

  @override
  void didUpdateWidget(covariant ZhiyunDesktopPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach(_player);
      widget.controller?._attach(_player);
    }
    if (oldWidget.url != widget.url ||
        oldWidget.preferWeb != widget.preferWeb ||
        oldWidget.initialStreamIndex != widget.initialStreamIndex) {
      _streamIndex = widget.initialStreamIndex.clamp(
        0,
        widget.streams.isEmpty ? 0 : widget.streams.length - 1,
      );
      _attemptedStreamIndices.clear();
      _errorText = null;
      if (!widget.preferWeb) {
        unawaited(_openCurrentStream());
      } else {
        _prepareWatchdogTimer?.cancel();
        unawaited(_player.pause());
      }
    }
  }

  @override
  void dispose() {
    _hideControlsTimer?.cancel();
    _prepareWatchdogTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    widget.controller?._detach(_player);
    _uiPosition.dispose();
    _uiDuration.dispose();
    _draggingSeconds.dispose();
    _focusNode.dispose();
    _player.dispose();
    unawaited(_streamProxy.dispose());
    super.dispose();
  }

  String _resolveStreamUrl() {
    if (widget.streams.isNotEmpty &&
        _streamIndex >= 0 &&
        _streamIndex < widget.streams.length) {
      final candidate = widget.streams[_streamIndex]['url']?.trim() ?? '';
      if (candidate.isNotEmpty) return candidate;
    }
    return widget.url.trim();
  }

  Map<String, String> _buildHeaders(String streamUrl) {
    final headers = <String, String>{
      'Referer': 'https://classroom.zju.edu.cn/',
      'Origin': 'https://classroom.zju.edu.cn',
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
    };
    final isSelfSignedLive = ZhiyunService.isSelfSignedLiveCdnUrl(
      streamUrl,
      isLive: widget.isLive,
    );
    if (!isSelfSignedLive) {
      final cookieParts = <String>[];
      if (widget.zhiyunCookies != null &&
          widget.zhiyunCookies!.trim().isNotEmpty) {
        cookieParts.add(widget.zhiyunCookies!.trim());
      }
      if (widget.ssoCookie != null && widget.ssoCookie!.trim().isNotEmpty) {
        final sso = widget.ssoCookie!.trim();
        cookieParts.add(sso.contains('=') ? sso : 'iPlanetDirectoryPro=$sso');
      }
      if (cookieParts.isNotEmpty) {
        headers['Cookie'] = cookieParts.join('; ');
      }
      if (widget.token != null && widget.token!.trim().isNotEmpty) {
        headers['Authorization'] = 'Bearer ${widget.token!.trim()}';
      }
    }
    return headers;
  }

  void _handleStreamFailure(String rawError) {
    _prepareWatchdogTimer?.cancel();
    final proxyErr = _streamProxy.lastError;
    final detail = (proxyErr != null && proxyErr.isNotEmpty)
        ? '$proxyErr ($rawError)'
        : rawError;
    DiagnosticLogService.instance.record(
      level: CelechronLogLevel.warning,
      module: 'zhiyun_player',
      operation: 'desktopStreamFailed',
      message: '线路 $_streamIndex 加载失败: $detail',
    );
    // 自动顺延尝试下一条可用候选流（与移动端 ZhiyunInlinePlayerView 一致）
    if (widget.streams.length > 1) {
      for (var i = 0; i < widget.streams.length; i++) {
        if (!_attemptedStreamIndices.contains(i)) {
          if (mounted) {
            setState(() => _streamIndex = i);
          } else {
            _streamIndex = i;
          }
          widget.onStreamChanged?.call(i);
          unawaited(_openCurrentStream());
          return;
        }
      }
    }
    if (mounted) {
      setState(() {
        _buffering = false;
        _errorText = detail;
      });
    }
  }

  Future<void> _openCurrentStream({
    Duration? resumePosition,
    bool forceRefreshSign = false,
  }) async {
    _prepareWatchdogTimer?.cancel();
    final seq = ++_openSeq;
    _attemptedStreamIndices.add(_streamIndex);

    var targetUrl = _resolveStreamUrl();
    if (targetUrl.isEmpty) {
      if (mounted) {
        setState(() {
          _buffering = false;
          _errorText = '未解析到可播放的直链地址';
        });
      }
      return;
    }
    if (forceRefreshSign) {
      targetUrl = ZhiyunService.refreshSignedPlayUrl(
        targetUrl,
        isLive: widget.isLive,
      );
    }
    if (mounted) {
      setState(() {
        _errorText = null;
        _buffering = true;
      });
    }

    final headers = _buildHeaders(targetUrl);
    String mediaUrl = targetUrl;
    Map<String, String>? mediaHeaders = headers;

    // 所有 HTTP/HTTPS 流媒体经本地回环代理转发，强制应用 applyZjuNetworkDefense（绕过 VPN/系统代理）
    final lower = targetUrl.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      try {
        mediaUrl = await _streamProxy.registerStream(
          targetUrl,
          headers: headers,
          resetExisting: true,
        );
        mediaHeaders = null;
      } catch (e) {
        DiagnosticLogService.instance.record(
          level: CelechronLogLevel.warning,
          module: 'zhiyun_player',
          operation: 'proxyBindFallback',
          message: '本地直连代理启动失败，回退直连播放: $e',
        );
      }
    }

    if (!mounted || seq != _openSeq) return;

    _prepareWatchdogTimer = Timer(const Duration(seconds: 12), () {
      if (!mounted || seq != _openSeq) return;
      final hasStarted =
          _player.state.playing ||
          _player.state.duration > Duration.zero ||
          _player.state.position > Duration.zero;
      if (!hasStarted && _errorText == null) {
        _handleStreamFailure('流媒体加载超时');
      }
    });

    try {
      await _player.open(
        Media(mediaUrl, httpHeaders: mediaHeaders),
        play: true,
      );
      if (!mounted || seq != _openSeq) return;
      await _player.setRate(_speed);
      await _player.setVolume(_muted ? 0.0 : _volume);
      if (resumePosition != null &&
          !widget.isLive &&
          resumePosition > Duration.zero) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (mounted && seq == _openSeq) {
          await _player.seek(resumePosition);
        }
      }
      _bumpControlsAutoHide();
    } catch (e) {
      if (mounted && seq == _openSeq) {
        _handleStreamFailure('$e');
      }
    }
  }

  void _bumpControlsAutoHide() {
    _hideControlsTimer?.cancel();
    if (!_showControls && mounted) {
      setState(() => _showControls = true);
    }
    _hideControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _player.state.playing && _draggingSeconds.value == null) {
        setState(() => _showControls = false);
      }
    });
  }

  void _togglePlayPause() {
    _player.playOrPause();
    _bumpControlsAutoHide();
  }

  Future<void> _cycleSpeed() async {
    final idx = _speeds.indexOf(_speed);
    final next = _speeds[(idx + 1) % _speeds.length];
    setState(() => _speed = next);
    await _player.setRate(next);
    _bumpControlsAutoHide();
  }

  Future<void> _switchStream(int index) async {
    if (index == _streamIndex || index < 0 || index >= widget.streams.length) {
      return;
    }
    final currentPos = _player.state.position;
    setState(() => _streamIndex = index);
    _attemptedStreamIndices.clear();
    widget.onStreamChanged?.call(index);
    await _openCurrentStream(resumePosition: currentPos);
  }

  void _toggleMute() {
    setState(() => _muted = !_muted);
    _player.setVolume(_muted ? 0.0 : _volume);
    _bumpControlsAutoHide();
  }

  void _openInBrowser() {
    final raw = (widget.livingroomUrl != null &&
            widget.livingroomUrl!.trim().isNotEmpty)
        ? widget.livingroomUrl!.trim()
        : _resolveStreamUrl();
    final url = ZhiyunService.appendTokenToUrl(
      raw,
      widget.token ?? ZhiyunService.getCachedZhiyunToken(),
    );
    ZhiyunService.openUrl(url);
  }

  Future<void> _openExpandedPlayer(
    BuildContext context, {
    required bool systemFullScreen,
  }) async {
    if (systemFullScreen) {
      await DesktopWindowService.instance.setSystemFullScreen(true);
    }
    if (!context.mounted) return;
    if (mounted) {
      setState(() => _expandedPlayerOpen = true);
    }
    try {
      await Navigator.of(context, rootNavigator: true).push(
        AelPageRoute<void>(
          fullscreenDialog: true,
          builder: (ctx) => _ZhiyunDesktopFullscreenPage(
            title: widget.title,
            player: _player,
            videoController: _videoController,
            positionNotifier: _uiPosition,
            durationNotifier: _uiDuration,
            isLive: widget.isLive,
            streams: widget.streams,
            getStreamIndex: () => _streamIndex,
            getSpeed: () => _speed,
            getMuted: () => _muted,
            initialSystemFullScreen: systemFullScreen,
            onCycleSpeed: _cycleSpeed,
            onSwitchStream: _switchStream,
            onToggleMute: _toggleMute,
          ),
        ),
      );
    } finally {
      await DesktopWindowService.instance.setSystemFullScreen(false);
      if (mounted) {
        setState(() => _expandedPlayerOpen = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AelTheme.colorsOf(context);

    if (widget.preferWeb) {
      return Container(
        color: AelMediaOverlayTokens.surface,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(AelSpacing.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              AelIcons.video,
              size: 28,
              color: AelMediaOverlayTokens.fgMuted,
            ),
            const SizedBox(height: AelSpacing.sm),
            const Text(
              '该课节需通过智云课堂网页端播放',
              style: TextStyle(color: AelMediaOverlayTokens.fg, fontSize: 14),
            ),
            const SizedBox(height: AelSpacing.md),
            AelButton(
              variant: AelButtonVariant.primary,
              icon: AelIcons.compass,
              label: '在浏览器中打开',
              onPressed: _openInBrowser,
            ),
          ],
        ),
      );
    }

    return RepaintBoundary(
      child: Focus(
        focusNode: _focusNode,
        onKeyEvent: (_, event) {
          if (event is! KeyDownEvent) return KeyEventResult.ignored;
          if (event.logicalKey == LogicalKeyboardKey.space) {
            _togglePlayPause();
            return KeyEventResult.handled;
          }
          if (!widget.isLive &&
              event.logicalKey == LogicalKeyboardKey.arrowRight) {
            final cur = _player.state.position;
            unawaited(_player.seek(cur + const Duration(seconds: 5)));
            _bumpControlsAutoHide();
            return KeyEventResult.handled;
          }
          if (!widget.isLive &&
              event.logicalKey == LogicalKeyboardKey.arrowLeft) {
            final target = _player.state.position - const Duration(seconds: 5);
            unawaited(_player.seek(target.isNegative ? Duration.zero : target));
            _bumpControlsAutoHide();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: MouseRegion(
          onHover: (_) => _bumpControlsAutoHide(),
          onEnter: (_) => _bumpControlsAutoHide(),
          child: Container(
            color: AelMediaOverlayTokens.surface,
            child: Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    _focusNode.requestFocus();
                    _togglePlayPause();
                  },
                  onDoubleTap: () =>
                      _openExpandedPlayer(context, systemFullScreen: true),
                  child: _expandedPlayerOpen
                      ? const ColoredBox(color: AelMediaOverlayTokens.surface)
                      : Video(
                          controller: _videoController,
                          controls: NoVideoControls,
                          fill: AelMediaOverlayTokens.surface,
                        ),
                ),
                if (_buffering && _errorText == null)
                  const Center(
                    child: CupertinoActivityIndicator(
                      radius: 14,
                      color: AelMediaOverlayTokens.fg,
                    ),
                  ),
                if (_errorText != null)
                  Container(
                    color: AelMediaOverlayTokens.scrim,
                    alignment: Alignment.center,
                    padding: const EdgeInsets.all(AelSpacing.lg),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          AelIcons.warning,
                          color: AelMediaOverlayTokens.warningIcon,
                          size: 26,
                        ),
                        const SizedBox(height: AelSpacing.sm),
                        const Text(
                          '流媒体加载失败，可重试或使用浏览器打开',
                          style: TextStyle(
                            color: AelMediaOverlayTokens.fg,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: AelSpacing.xs),
                        Text(
                          _errorText!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: AelMediaOverlayTokens.fgMuted,
                            fontSize: 11.5,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: AelSpacing.md),
                        Wrap(
                          spacing: AelSpacing.sm,
                          children: [
                            AelButton(
                              variant: AelButtonVariant.tonal,
                              icon: AelIcons.refresh,
                              label: '重试',
                              onPressed: () {
                                _attemptedStreamIndices.clear();
                                unawaited(
                                  _openCurrentStream(forceRefreshSign: true),
                                );
                              },
                            ),
                            AelButton(
                              variant: AelButtonVariant.primary,
                              icon: AelIcons.compass,
                              label: '浏览器打开',
                              onPressed: _openInBrowser,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    opacity: _showControls || !_player.state.playing ? 1.0 : 0.0,
                    child: IgnorePointer(
                      ignoring: !_showControls && _player.state.playing,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(12, 18, 12, 8),
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              AelMediaOverlayTokens.transparent,
                              AelMediaOverlayTokens.scrim,
                            ],
                          ),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!widget.isLive)
                              _DesktopProgressSlider(
                                positionNotifier: _uiPosition,
                                durationNotifier: _uiDuration,
                                draggingSeconds: _draggingSeconds,
                                activeColor: colors.primary,
                                onSeek: (target) async {
                                  await _player.seek(target);
                                  _uiPosition.value = target;
                                  _bumpControlsAutoHide();
                                },
                              ),
                            Row(
                              children: [
                                _PlayerIconBtn(
                                  icon: _player.state.playing
                                      ? AelIcons.pause
                                      : AelIcons.play,
                                  tooltip: _player.state.playing ? '暂停' : '播放',
                                  onTap: _togglePlayPause,
                                ),
                                const SizedBox(width: 6),
                                _DesktopTimeLabel(
                                  isLive: widget.isLive,
                                  positionNotifier: _uiPosition,
                                  durationNotifier: _uiDuration,
                                  draggingSeconds: _draggingSeconds,
                                  fontSize: 12,
                                ),
                                const Spacer(),
                                if (widget.streams.length > 1)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: _PlayerPillBtn(
                                      label:
                                          widget.streams[_streamIndex]['label'] ??
                                          '线路${_streamIndex + 1}',
                                      onTap: () => _switchStream(
                                        (_streamIndex + 1) %
                                            widget.streams.length,
                                      ),
                                    ),
                                  ),
                                if (!widget.isLive)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: _PlayerPillBtn(
                                      label: '${_speed}x',
                                      onTap: _cycleSpeed,
                                    ),
                                  ),
                                _PlayerIconBtn(
                                  icon: _muted
                                      ? AelIcons.volumeOff
                                      : AelIcons.volumeOn,
                                  tooltip: _muted ? '取消静音' : '静音',
                                  onTap: _toggleMute,
                                ),
                                const SizedBox(width: 4),
                                _PlayerIconBtn(
                                  icon: AelIcons.windowFullscreen,
                                  tooltip: '窗口全屏',
                                  onTap: () => _openExpandedPlayer(
                                    context,
                                    systemFullScreen: false,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                _PlayerIconBtn(
                                  icon: AelIcons.fullscreen,
                                  tooltip: '全屏',
                                  onTap: () => _openExpandedPlayer(
                                    context,
                                    systemFullScreen: true,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ZhiyunDesktopFullscreenPage extends StatefulWidget {
  const _ZhiyunDesktopFullscreenPage({
    required this.title,
    required this.player,
    required this.videoController,
    required this.positionNotifier,
    required this.durationNotifier,
    required this.isLive,
    required this.streams,
    required this.getStreamIndex,
    required this.getSpeed,
    required this.getMuted,
    required this.initialSystemFullScreen,
    required this.onCycleSpeed,
    required this.onSwitchStream,
    required this.onToggleMute,
  });

  final String title;
  final Player player;
  final VideoController videoController;
  final ValueNotifier<Duration> positionNotifier;
  final ValueNotifier<Duration> durationNotifier;
  final bool isLive;
  final List<Map<String, String>> streams;
  final int Function() getStreamIndex;
  final double Function() getSpeed;
  final bool Function() getMuted;
  final bool initialSystemFullScreen;
  final Future<void> Function() onCycleSpeed;
  final Future<void> Function(int) onSwitchStream;
  final VoidCallback onToggleMute;

  @override
  State<_ZhiyunDesktopFullscreenPage> createState() =>
      _ZhiyunDesktopFullscreenPageState();
}

class _ZhiyunDesktopFullscreenPageState
    extends State<_ZhiyunDesktopFullscreenPage> {
  final List<StreamSubscription<dynamic>> _subs = [];
  final ValueNotifier<double?> _draggingSeconds = ValueNotifier<double?>(null);
  late bool _isSystemFullScreen;
  bool _showControls = true;
  Timer? _hideControlsTimer;

  @override
  void initState() {
    super.initState();
    _isSystemFullScreen = widget.initialSystemFullScreen;
    _subs.add(
      widget.player.stream.playing.listen((_) {
        if (mounted) setState(() {});
      }),
    );
    _bumpControlsAutoHide();
  }

  @override
  void dispose() {
    _hideControlsTimer?.cancel();
    _draggingSeconds.dispose();
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }

  void _bumpControlsAutoHide() {
    _hideControlsTimer?.cancel();
    if (!_showControls && mounted) {
      setState(() => _showControls = true);
    }
    _hideControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted &&
          widget.player.state.playing &&
          _draggingSeconds.value == null) {
        setState(() => _showControls = false);
      }
    });
  }

  Future<void> _exitToInline() async {
    if (_isSystemFullScreen) {
      _isSystemFullScreen = false;
      await DesktopWindowService.instance.setSystemFullScreen(false);
      // 等待 DWM 完成窗口几何恢复后的首帧合成，避免退回转场与 Win32 resize 竞争引发撕裂。
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(milliseconds: 64),
        onTimeout: () {},
      );
    }
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _onWindowFullScreenTap() async {
    if (_isSystemFullScreen) {
      // 从系统全屏无缝切回窗口全屏（保持播放器撑满窗口）
      await DesktopWindowService.instance.setSystemFullScreen(false);
      if (mounted) {
        setState(() => _isSystemFullScreen = false);
        _bumpControlsAutoHide();
      }
    } else {
      // 当前已处于窗口全屏：退出回到常规内联播放
      await _exitToInline();
    }
  }

  Future<void> _onSystemFullScreenTap() async {
    if (_isSystemFullScreen) {
      // 当前已处于系统全屏：退出系统全屏并回到常规内联播放
      await _exitToInline();
    } else {
      // 从窗口全屏无缝升级为操作系统真全屏
      await DesktopWindowService.instance.setSystemFullScreen(true);
      if (mounted) {
        setState(() => _isSystemFullScreen = true);
        _bumpControlsAutoHide();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = AelTheme.colorsOf(context);
    final streamIdx = widget.getStreamIndex();
    final muted = widget.getMuted();
    final speed = widget.getSpeed();
    final controlsVisible = _showControls || !widget.player.state.playing;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            unawaited(_exitToInline()),
        const SingleActivator(LogicalKeyboardKey.space): () {
          widget.player.playOrPause();
          _bumpControlsAutoHide();
        },
        if (!widget.isLive)
          const SingleActivator(LogicalKeyboardKey.arrowRight): () {
            final cur = widget.player.state.position;
            unawaited(widget.player.seek(cur + const Duration(seconds: 5)));
            _bumpControlsAutoHide();
          },
        if (!widget.isLive)
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
            final target =
                widget.player.state.position - const Duration(seconds: 5);
            unawaited(
              widget.player.seek(target.isNegative ? Duration.zero : target),
            );
            _bumpControlsAutoHide();
          },
      },
      child: Focus(
        autofocus: true,
        child: CupertinoPageScaffold(
          backgroundColor: AelMediaOverlayTokens.surface,
          child: MouseRegion(
            onHover: (_) => _bumpControlsAutoHide(),
            onEnter: (_) => _bumpControlsAutoHide(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    widget.player.playOrPause();
                    _bumpControlsAutoHide();
                  },
                  onDoubleTap: () => unawaited(_exitToInline()),
                  child: Video(
                    controller: widget.videoController,
                    controls: NoVideoControls,
                    fill: AelMediaOverlayTokens.surface,
                  ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    opacity: controlsVisible ? 1.0 : 0.0,
                    child: IgnorePointer(
                      ignoring: !controlsVisible,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              AelMediaOverlayTokens.scrim,
                              AelMediaOverlayTokens.transparent,
                            ],
                          ),
                        ),
                        child: Row(
                          children: [
                            _PlayerIconBtn(
                              icon: AelIcons.back,
                              tooltip: '返回 (Esc)',
                              onTap: () => unawaited(_exitToInline()),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: AelMediaOverlayTokens.fg,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 16,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    opacity: controlsVisible ? 1.0 : 0.0,
                    child: IgnorePointer(
                      ignoring: !controlsVisible,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AelMediaOverlayTokens.pillBg,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!widget.isLive)
                              _DesktopProgressSlider(
                                positionNotifier: widget.positionNotifier,
                                durationNotifier: widget.durationNotifier,
                                draggingSeconds: _draggingSeconds,
                                activeColor: colors.primary,
                                trackHeight: 3.5,
                                thumbRadius: 6,
                                overlayRadius: 12,
                                onSeek: (target) async {
                                  await widget.player.seek(target);
                                  widget.positionNotifier.value = target;
                                  _bumpControlsAutoHide();
                                },
                              ),
                            Row(
                              children: [
                                _PlayerIconBtn(
                                  icon: widget.player.state.playing
                                      ? AelIcons.pause
                                      : AelIcons.play,
                                  tooltip: widget.player.state.playing
                                      ? '暂停'
                                      : '播放',
                                  onTap: () {
                                    widget.player.playOrPause();
                                    _bumpControlsAutoHide();
                                  },
                                ),
                                const SizedBox(width: 8),
                                _DesktopTimeLabel(
                                  isLive: widget.isLive,
                                  positionNotifier: widget.positionNotifier,
                                  durationNotifier: widget.durationNotifier,
                                  draggingSeconds: _draggingSeconds,
                                  fontSize: 12.5,
                                ),
                                const Spacer(),
                                if (widget.streams.length > 1)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: _PlayerPillBtn(
                                      label:
                                          widget.streams[streamIdx]['label'] ??
                                          '线路${streamIdx + 1}',
                                      onTap: () async {
                                        await widget.onSwitchStream(
                                          (streamIdx + 1) %
                                              widget.streams.length,
                                        );
                                        if (mounted) setState(() {});
                                        _bumpControlsAutoHide();
                                      },
                                    ),
                                  ),
                                if (!widget.isLive)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 6),
                                    child: _PlayerPillBtn(
                                      label: '${speed}x',
                                      onTap: () async {
                                        await widget.onCycleSpeed();
                                        if (mounted) setState(() {});
                                        _bumpControlsAutoHide();
                                      },
                                    ),
                                  ),
                                _PlayerIconBtn(
                                  icon: muted
                                      ? AelIcons.volumeOff
                                      : AelIcons.volumeOn,
                                  tooltip: muted ? '取消静音' : '静音',
                                  onTap: () {
                                    widget.onToggleMute();
                                    if (mounted) setState(() {});
                                    _bumpControlsAutoHide();
                                  },
                                ),
                                const SizedBox(width: 6),
                                _PlayerIconBtn(
                                  icon: AelIcons.windowFullscreen,
                                  active: !_isSystemFullScreen,
                                  tooltip: _isSystemFullScreen
                                      ? '切换为窗口全屏'
                                      : '退出窗口全屏',
                                  onTap: () =>
                                      unawaited(_onWindowFullScreenTap()),
                                ),
                                const SizedBox(width: 6),
                                _PlayerIconBtn(
                                  icon: _isSystemFullScreen
                                      ? AelIcons.fullscreenExit
                                      : AelIcons.fullscreen,
                                  active: _isSystemFullScreen,
                                  tooltip: _isSystemFullScreen ? '退出全屏' : '全屏',
                                  onTap: () =>
                                      unawaited(_onSystemFullScreenTap()),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

String _formatDesktopDuration(Duration d) {
  final totalSec = d.inSeconds.clamp(0, 359999);
  final h = totalSec ~/ 3600;
  final m = (totalSec % 3600) ~/ 60;
  final s = totalSec % 60;
  final mm = m.toString().padLeft(2, '0');
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

/// 局部监听进度条，避免播放进度刷新时触发整个播放器与 Video 纹理重建。
class _DesktopProgressSlider extends StatelessWidget {
  const _DesktopProgressSlider({
    required this.positionNotifier,
    required this.durationNotifier,
    required this.draggingSeconds,
    required this.activeColor,
    required this.onSeek,
    this.trackHeight = 3.0,
    this.thumbRadius = 5.5,
    this.overlayRadius = 11.0,
  });

  final ValueNotifier<Duration> positionNotifier;
  final ValueNotifier<Duration> durationNotifier;
  final ValueNotifier<double?> draggingSeconds;
  final Color activeColor;
  final Future<void> Function(Duration target) onSeek;
  final double trackHeight;
  final double thumbRadius;
  final double overlayRadius;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        positionNotifier,
        durationNotifier,
        draggingSeconds,
      ]),
      builder: (context, _) {
        final dur = durationNotifier.value;
        final totalSec = dur.inMilliseconds > 0
            ? dur.inMilliseconds / 1000.0
            : 0.0;
        if (totalSec <= 0) return const SizedBox.shrink();
        final pos = positionNotifier.value;
        final currentSec =
            draggingSeconds.value ??
            (pos.inMilliseconds / 1000.0).clamp(0.0, totalSec);
        return Material(
          color: AelMediaOverlayTokens.transparent,
          child: SliderTheme(
            data: SliderThemeData(
              trackHeight: trackHeight,
              thumbShape: RoundSliderThumbShape(
                enabledThumbRadius: thumbRadius,
              ),
              overlayShape: RoundSliderOverlayShape(
                overlayRadius: overlayRadius,
              ),
              activeTrackColor: activeColor,
              inactiveTrackColor: AelMediaOverlayTokens.trackInactive,
              thumbColor: AelMediaOverlayTokens.fg,
            ),
            child: Slider(
              value: currentSec.clamp(0.0, totalSec),
              min: 0.0,
              max: totalSec,
              onChangeStart: (v) => draggingSeconds.value = v,
              onChanged: (v) => draggingSeconds.value = v,
              onChangeEnd: (v) async {
                draggingSeconds.value = null;
                await onSeek(Duration(milliseconds: (v * 1000).round()));
              },
            ),
          ),
        );
      },
    );
  }
}

/// 局部监听时间文本，避免播放进度刷新时触发播放器外层重建。
class _DesktopTimeLabel extends StatelessWidget {
  const _DesktopTimeLabel({
    required this.isLive,
    required this.positionNotifier,
    required this.durationNotifier,
    required this.draggingSeconds,
    required this.fontSize,
  });

  final bool isLive;
  final ValueNotifier<Duration> positionNotifier;
  final ValueNotifier<Duration> durationNotifier;
  final ValueNotifier<double?> draggingSeconds;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    if (isLive) {
      return Text(
        '直播中',
        style: TextStyle(color: AelMediaOverlayTokens.fg, fontSize: fontSize),
      );
    }
    return ListenableBuilder(
      listenable: Listenable.merge([
        positionNotifier,
        durationNotifier,
        draggingSeconds,
      ]),
      builder: (context, _) {
        final dur = durationNotifier.value;
        final drag = draggingSeconds.value;
        final cur = drag != null
            ? Duration(milliseconds: (drag * 1000).round())
            : positionNotifier.value;
        return Text(
          '${_formatDesktopDuration(cur)} / ${_formatDesktopDuration(dur)}',
          style: TextStyle(
            color: AelMediaOverlayTokens.fg,
            fontSize: fontSize,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        );
      },
    );
  }
}

class _PlayerIconBtn extends StatelessWidget {
  const _PlayerIconBtn({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final accent = AelTheme.colorsOf(context).primary;
    return Tooltip(
      message: tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: active
                  ? accent.withValues(alpha: 0.85)
                  : AelMediaOverlayTokens.controlBg,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, color: AelMediaOverlayTokens.fg, size: 17),
          ),
        ),
      ),
    );
  }
}

class _PlayerPillBtn extends StatelessWidget {
  const _PlayerPillBtn({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: AelMediaOverlayTokens.controlBorder,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: AelMediaOverlayTokens.fg,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
