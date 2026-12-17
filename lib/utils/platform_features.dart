import 'dart:io';

final class PlatformFeatures {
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
    return Platform.isWindows;
  }

  static bool get isMacOS {
    return Platform.isMacOS;
  }

  static bool get isLinux {
    return Platform.isLinux;
  }

  static bool get isDesktop {
    return isWindows || isMacOS || isLinux;
  }

  static bool get isOhos {
    return Platform.operatingSystem == 'ohos';
  }

  static bool get isAndroid {
    return Platform.isAndroid;
  }

  static bool get isIOS {
    return Platform.isIOS;
  }

  /// Android / iOS：使用 Flutter 移动端插件实现原生能力（日历、通知、文件选择等）。
  static bool get usesFlutterPlugins {
    return isAndroid || isIOS;
  }
}
