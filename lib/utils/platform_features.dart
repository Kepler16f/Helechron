import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

enum DebugPlatformOverride { windows, macos, linux, android, ios, ohos }

final class PlatformFeatures {
  @visibleForTesting
  static DebugPlatformOverride? debugOverride;

  static bool get hasBackgroundRefresh {
    return isOhos || isAndroid || isIOS || isDesktop;
  }

  static bool get hasNotificationSupport {
    return isOhos || isAndroid || isIOS || isDesktop;
  }

  static bool get hasWidgetSupport {
    return isOhos || isAndroid || isIOS;
  }

  static bool get hasSystemCalendarSync {
    return isOhos || isAndroid || isIOS;
  }

  static bool get hasSystemTray {
    return isDesktop;
  }

  static bool get supportsSystemAccent {
    return isAndroid || isDesktop;
  }

  static bool get hasInAppUpdateCheck {
    return isAndroid || isDesktop;
  }

  static bool get isMobile {
    return isOhos || isAndroid || isIOS;
  }

  static bool get isWindows {
    final override = debugOverride;
    if (override != null) return override == DebugPlatformOverride.windows;
    return Platform.isWindows;
  }

  static bool get isMacOS {
    final override = debugOverride;
    if (override != null) return override == DebugPlatformOverride.macos;
    return Platform.isMacOS;
  }

  static bool get isLinux {
    final override = debugOverride;
    if (override != null) return override == DebugPlatformOverride.linux;
    return Platform.isLinux;
  }

  static bool get isDesktop {
    return isWindows || isMacOS || isLinux;
  }

  static bool get isOhos {
    final override = debugOverride;
    if (override != null) return override == DebugPlatformOverride.ohos;
    return Platform.operatingSystem == 'ohos';
  }

  static bool get isAndroid {
    final override = debugOverride;
    if (override != null) return override == DebugPlatformOverride.android;
    return Platform.isAndroid;
  }

  static bool get isIOS {
    final override = debugOverride;
    if (override != null) return override == DebugPlatformOverride.ios;
    return Platform.isIOS;
  }

  /// Android / iOS：使用 Flutter 移动端插件实现原生能力（日历、通知、文件选择等）。
  static bool get usesFlutterPlugins {
    return isAndroid || isIOS;
  }
}
