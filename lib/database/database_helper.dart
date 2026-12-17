import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:celechron/services/secure_storage_service.dart';

import 'package:celechron/model/task.dart';
import 'package:celechron/worker/fuse.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/period.dart';
import 'package:celechron/model/option.dart';
import 'package:celechron/design/theme/ael_theme_config.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'adapters/duration_adapter.dart';
import 'adapters/scholar_adapter.dart';
import 'adapters/deadline_adapter.dart';
import 'adapters/period_adapter.dart';
import 'adapters/fuse_adapter.dart';
import 'adapters/course_id_map_adapter.dart';

class DatabaseHelper {
  late final Box optionsBox;
  late final Box scholarBox;
  late final Box taskBox;
  late final Box flowBox;
  late final Box originalWebPageBox;
  late final Box fuseBox;
  late final Box customGpaBox;
  late final FlutterSecureStorage secureStorage;

  Future<void> init() async {
    Hive.registerAdapter(DurationAdapter());
    Hive.registerAdapter(ScholarAdapter());
    Hive.registerAdapter(DeadlineStatusAdapter());
    Hive.registerAdapter(DeadlineTypeAdapter());
    Hive.registerAdapter(DeadlineRepeatTypeAdapter());
    Hive.registerAdapter(DeadlineAdapter());
    Hive.registerAdapter(PeriodTypeAdapter());
    Hive.registerAdapter(PeriodAdapter());
    Hive.registerAdapter(FuseAdapter());
    Hive.registerAdapter(CourseIdMapAdapter());
    optionsBox = await Hive.openBox(dbOptions);
    scholarBox = await Hive.openBox(dbScholar);
    taskBox = await Hive.openBox(dbTask);
    flowBox = await Hive.openBox(dbFlow);
    originalWebPageBox = await Hive.openBox(dbOriginalWebPage);
    fuseBox = await Hive.openBox(dbFuse);
    customGpaBox = await Hive.openBox(dbCustomGpa);
    secureStorage = const FlutterSecureStorage();
  }

  // Options
  final String dbOptions = 'dbOptions';
  final String kWorkTime = 'workTime';
  final String kRestTime = 'restTime';
  final String kAllowTime = 'allowTime';
  final String kGpaStrategy = 'gpaStrategy';
  final String kPushOnGradeChange = 'pushOnGradeChange';
  final String kPushOnDdlReminder = 'pushOnDdlReminder';
  final String kBrightnessMode = 'brightnessMode';
  final String kCourseIdMappingList = 'courseIdMappingList';
  final String kHideHomeGpa = 'hideHomeGpa';
  final String kAsyncRefresh = 'asyncRefresh';
  final String kCalendarReminderMode = 'calendarReminderMode';
  final String kCalendarSyncEnabled = 'calendarSyncEnabled';
  final String kBottomBarFloating = 'bottomBarFloating';
  final String kBottomBarImmersiveLight = 'bottomBarImmersiveLight';
  final String kBottomBarMaterialLevel = 'bottomBarMaterialLevel';
  final String kPushOnExamReminder = 'pushOnExamReminder';
  final String kEcardLowBalanceThreshold = 'ecardLowBalanceThreshold';
  final String kDownloadPath = 'downloadPath';
  final String kThemeColorSource = 'themeColorSource';
  final String kThemeSeedColorValue = 'themeSeedColorValue';
  final String kThemePaletteStyle = 'themePaletteStyle';
  final String kThemeContrastLevel = 'themeContrastLevel';

  Option getOption() {
    return Option(
      workTime: getWorkTime().obs,
      restTime: getRestTime().obs,
      allowTime: getAllowTime().obs,
      gpaStrategy: getGpaStrategy().obs,
      pushOnGradeChange: getPushOnGradeChange().obs,
      pushOnDdlReminder: getPushOnDdlReminder().obs,
      brightnessMode: getBrightnessMode().obs,
      courseIdMappingList: getCourseIdMappingList().obs,
      hideHomeGpa: getHideHomeGpa().obs,
      asyncRefresh: getAsyncRefresh().obs,
      calendarReminderMode: getCalendarReminderMode().obs,
      calendarSyncEnabled: getCalendarSyncEnabled().obs,
      bottomBarFloating: getBottomBarFloating().obs,
      bottomBarImmersiveLight: getBottomBarImmersiveLight().obs,
      bottomBarMaterialLevel: getBottomBarMaterialLevel().obs,
      pushOnExamReminder: getPushOnExamReminder().obs,
      ecardLowBalanceThreshold: getEcardLowBalanceThreshold().obs,
      downloadPath: getDownloadPath().obs,
      themeColorSource: getThemeColorSource().obs,
      themeSeedColorValue: getThemeSeedColorValue().obs,
      themePaletteStyle: getThemePaletteStyle().obs,
      themeContrastLevel: getThemeContrastLevel().obs,
    );
  }

  Duration getWorkTime() {
    if (optionsBox.get(kWorkTime) == null) {
      optionsBox.put(kWorkTime, const Duration(minutes: 45));
    }
    return optionsBox.get(kWorkTime);
  }

  void setWorkTime(Duration workTime) {
    optionsBox.put(kWorkTime, workTime);
  }

  Duration getRestTime() {
    if (optionsBox.get(kRestTime) == null) {
      optionsBox.put(kRestTime, const Duration(minutes: 15));
    }
    return optionsBox.get(kRestTime);
  }

  void setRestTime(Duration restTime) {
    optionsBox.put(kRestTime, restTime);
  }

  Map<DateTime, DateTime> getAllowTime() {
    if (optionsBox.get(kAllowTime) == null) {
      Map<DateTime, DateTime> base = {};
      base[DateTime(0, 0, 0, 8, 0)] = DateTime(0, 0, 0, 11, 35);
      base[DateTime(0, 0, 0, 14, 15)] = DateTime(0, 0, 0, 23, 00);
      optionsBox.put(kAllowTime, base);
    }
    return Map<DateTime, DateTime>.from(optionsBox.get(kAllowTime));
  }

  Future<void> setAllowTime(Map<DateTime, DateTime> allowTime) async {
    await optionsBox.put(kAllowTime, allowTime);
  }

  GpaStrategy getGpaStrategy() {
    if (optionsBox.get(kGpaStrategy) == null) {
      optionsBox.put(kGpaStrategy, 0);
    }
    return GpaStrategy.values[optionsBox.get(kGpaStrategy)];
  }

  Future<void> setGpaStrategy(GpaStrategy gpaStrategy) async {
    await optionsBox.put(kGpaStrategy, gpaStrategy.index);
  }

  bool getPushOnGradeChange() {
    if (optionsBox.get(kPushOnGradeChange) == null) {
      optionsBox.put(kPushOnGradeChange, true);
    }
    return optionsBox.get(kPushOnGradeChange);
  }

  Future<void> setPushOnGradeChange(bool pushOnGradeChange) async {
    await optionsBox.put(kPushOnGradeChange, pushOnGradeChange);
  }

  bool getPushOnDdlReminder() {
    if (optionsBox.get(kPushOnDdlReminder) == null) {
      optionsBox.put(kPushOnDdlReminder, true);
    }
    return optionsBox.get(kPushOnDdlReminder);
  }

  Future<void> setPushOnDdlReminder(bool pushOnDdlReminder) async {
    await optionsBox.put(kPushOnDdlReminder, pushOnDdlReminder);
  }

  Future<void> setBrightnessMode(BrightnessMode brightness) async {
    await optionsBox.put(kBrightnessMode, brightness.index);
  }

  BrightnessMode getBrightnessMode() {
    if (optionsBox.get(kBrightnessMode) == null) {
      optionsBox.put(kBrightnessMode, BrightnessMode.system.index);
    }
    return BrightnessMode.values[optionsBox.get(kBrightnessMode)];
  }

  bool getHideHomeGpa() {
    if (optionsBox.get(kHideHomeGpa) == null) {
      optionsBox.put(kHideHomeGpa, false);
    }
    return optionsBox.get(kHideHomeGpa);
  }

  Future<void> setHideHomeGpa(bool hideHomeGpa) async {
    await optionsBox.put(kHideHomeGpa, hideHomeGpa);
  }

  // 异步刷新：数据边刷出边显示。默认关闭，即等全部刷完后一次性更新
  bool getAsyncRefresh() {
    if (optionsBox.get(kAsyncRefresh) == null) {
      optionsBox.put(kAsyncRefresh, false);
    }
    return optionsBox.get(kAsyncRefresh);
  }

  Future<void> setAsyncRefresh(bool asyncRefresh) async {
    await optionsBox.put(kAsyncRefresh, asyncRefresh);
  }

  CalendarReminderMode getCalendarReminderMode() {
    if (optionsBox.get(kCalendarReminderMode) == null) {
      optionsBox.put(
        kCalendarReminderMode,
        CalendarReminderMode.notification.index,
      );
    }
    return CalendarReminderMode.values[optionsBox.get(kCalendarReminderMode)];
  }

  Future<void> setCalendarReminderMode(CalendarReminderMode mode) async {
    await optionsBox.put(kCalendarReminderMode, mode.index);
  }

  bool? getStoredCalendarSyncEnabled() {
    final raw = optionsBox.get(kCalendarSyncEnabled);
    return raw is bool ? raw : null;
  }

  bool getCalendarSyncEnabled() {
    return optionsBox.get(kCalendarSyncEnabled) == true;
  }

  Future<void> setCalendarSyncEnabled(bool enabled) async {
    await optionsBox.put(kCalendarSyncEnabled, enabled);
  }

  bool getBottomBarFloating() {
    if (optionsBox.get(kBottomBarFloating) == null) {
      optionsBox.put(kBottomBarFloating, false);
    }
    return optionsBox.get(kBottomBarFloating);
  }

  Future<void> setBottomBarFloating(bool floating) async {
    await optionsBox.put(kBottomBarFloating, floating);
  }

  bool getBottomBarImmersiveLight() {
    if (optionsBox.get(kBottomBarImmersiveLight) == null) {
      optionsBox.put(kBottomBarImmersiveLight, false);
    }
    return optionsBox.get(kBottomBarImmersiveLight);
  }

  Future<void> setBottomBarImmersiveLight(bool immersive) async {
    await optionsBox.put(kBottomBarImmersiveLight, immersive);
  }

  int getBottomBarMaterialLevel() {
    if (optionsBox.get(kBottomBarMaterialLevel) == null) {
      optionsBox.put(kBottomBarMaterialLevel, 10);
    }
    return optionsBox.get(kBottomBarMaterialLevel);
  }

  Future<void> setBottomBarMaterialLevel(int level) async {
    await optionsBox.put(kBottomBarMaterialLevel, level);
  }

  ThemeColorSource getThemeColorSource() {
    final raw = optionsBox.get(kThemeColorSource);
    if (raw is int && raw >= 0 && raw < ThemeColorSource.values.length) {
      return ThemeColorSource.values[raw];
    }
    return ThemeColorSource.defaultBlue;
  }

  Future<void> setThemeColorSource(ThemeColorSource source) async {
    await optionsBox.put(kThemeColorSource, source.index);
  }

  int getThemeSeedColorValue() {
    final raw = optionsBox.get(kThemeSeedColorValue);
    if (raw is int) return raw;
    return AelPalettePresets.defaultBlueValue;
  }

  Future<void> setThemeSeedColorValue(int value) async {
    await optionsBox.put(kThemeSeedColorValue, value);
  }

  ThemePaletteStyle getThemePaletteStyle() {
    final raw = optionsBox.get(kThemePaletteStyle);
    if (raw is int && raw >= 0 && raw < ThemePaletteStyle.values.length) {
      return ThemePaletteStyle.values[raw];
    }
    return ThemePaletteStyle.tonalSpot;
  }

  Future<void> setThemePaletteStyle(ThemePaletteStyle style) async {
    await optionsBox.put(kThemePaletteStyle, style.index);
  }

  ThemeContrastLevel getThemeContrastLevel() {
    final raw = optionsBox.get(kThemeContrastLevel);
    if (raw is int && raw >= 0 && raw < ThemeContrastLevel.values.length) {
      return ThemeContrastLevel.values[raw];
    }
    return ThemeContrastLevel.standard;
  }

  Future<void> setThemeContrastLevel(ThemeContrastLevel level) async {
    await optionsBox.put(kThemeContrastLevel, level.index);
  }

  bool getPushOnExamReminder() {
    if (optionsBox.get(kPushOnExamReminder) == null) {
      optionsBox.put(kPushOnExamReminder, true);
    }
    return optionsBox.get(kPushOnExamReminder);
  }

  Future<void> setPushOnExamReminder(bool pushOnExamReminder) async {
    await optionsBox.put(kPushOnExamReminder, pushOnExamReminder);
  }

  double getEcardLowBalanceThreshold() {
    if (optionsBox.get(kEcardLowBalanceThreshold) == null) {
      optionsBox.put(kEcardLowBalanceThreshold, 15.0);
    }
    final raw = optionsBox.get(kEcardLowBalanceThreshold);
    if (raw is num) {
      return raw.toDouble();
    }
    return 15.0;
  }

  Future<void> setEcardLowBalanceThreshold(double threshold) async {
    await optionsBox.put(kEcardLowBalanceThreshold, threshold);
  }

  String getDownloadPath() {
    if (optionsBox.get(kDownloadPath) == null) {
      optionsBox.put(kDownloadPath, '');
    }
    return optionsBox.get(kDownloadPath)?.toString() ?? '';
  }

  Future<void> setDownloadPath(String path) async {
    await optionsBox.put(kDownloadPath, path);
  }

  List<CourseIdMap> getCourseIdMappingList() {
    if (optionsBox.get(kCourseIdMappingList) == null) {
      optionsBox.put(kCourseIdMappingList, <CourseIdMap>[]);
    }
    return List<CourseIdMap>.from(optionsBox.get(kCourseIdMappingList));
  }

  Future<void> setCourseIdMappingList(
    List<CourseIdMap> courseIdMappingList,
  ) async {
    await optionsBox.put(kCourseIdMappingList, courseIdMappingList);
  }

  // Flow
  final String dbFlow = 'dbFlow';
  final String kFlowList = 'flowList';
  final String kFlowListUpdateTime = 'flowListUpdateTime';

  List<Period> getFlowList() {
    return List<Period>.from(flowBox.get(kFlowList) ?? <Period>[]);
  }

  Future<void> setFlowList(List<Period> flowList) async {
    await flowBox.put(kFlowList, flowList);
  }

  DateTime getFlowListUpdateTime() {
    return flowBox.get(kFlowListUpdateTime) ??
        DateTime.fromMicrosecondsSinceEpoch(0);
  }

  Future<void> setFlowListUpdateTime(DateTime flowListUpdateTime) async {
    await flowBox.put(kFlowListUpdateTime, flowListUpdateTime);
  }

  // Task
  final String dbTask = 'dbDeadline';
  final String kTaskList = 'deadlineList';
  final String kTaskListUpdateTime = 'deadlineListUpdateTime';

  List<Task> getTaskList() {
    return List<Task>.from(taskBox.get(kTaskList) ?? <Task>[]);
  }

  Future<void> setTaskList(List<Task> deadlineList) async {
    await taskBox.put(kTaskList, deadlineList);
  }

  DateTime getTaskListUpdateTime() {
    return taskBox.get(kTaskListUpdateTime) ??
        DateTime.fromMicrosecondsSinceEpoch(0);
  }

  Future<void> setTaskListUpdateTime(DateTime deadlineListUpdateTime) async {
    await taskBox.put(kTaskListUpdateTime, deadlineListUpdateTime);
  }

  // Scholar
  final String dbScholar = 'dbUser';
  final String kUsername = 'username';
  final String kPassword = 'password';

  Future<Scholar> getScholar() async {
    var scholar = scholarBox.get('user', defaultValue: Scholar());
    final savedUsername = await secureStorage.read(key: kUsername);
    final savedPassword = await secureStorage.read(key: kPassword);
    if (savedUsername != null && savedUsername.isNotEmpty) {
      scholar.username = savedUsername;
    }
    if (savedPassword != null && savedPassword.isNotEmpty) {
      scholar.password = savedPassword;
    }
    scholar.db = this;
    return scholar;
  }

  Future<void> setScholar(Scholar scholar) async {
    await scholarBox.put('user', scholar);
    await secureStorage.write(key: kUsername, value: scholar.username);
    await secureStorage.write(key: kPassword, value: scholar.password);
  }

  Future<void> removeScholar() async {
    await scholarBox.delete('user');
    await secureStorage.delete(key: kUsername);
    await secureStorage.delete(key: kPassword);
  }

  // Original Web Page
  final String dbOriginalWebPage = 'dbOriginalWebPage';

  String? getCachedWebPage(String key) {
    return originalWebPageBox.get(key);
  }

  Future<void> setCachedWebPage(String key, String value) async {
    await originalWebPageBox.put(key, value);
  }

  Future<void> removeCachedWebPage(String key) async {
    await originalWebPageBox.delete(key);
  }

  Future<void> removeAllCachedWebPage() async {
    await originalWebPageBox.clear();
  }

  // Fuse
  final String dbFuse = 'dbFuse';

  Fuse getFuse() {
    return fuseBox.get('fuse') ?? Fuse();
  }

  Future<void> setFuse(Fuse fuse) async {
    await fuseBox.put('fuse', fuse);
  }

  final String dbCustomGpa = 'dbCustomGpa';
  final String dbWeightedGpa = 'dbWeightedGpa';

  Map<String, bool> getCustomGpa() {
    return Map<String, bool>.from(customGpaBox.get('selectList') ?? {});
  }

  Future<void> setCustomGpa(Map<String, bool> selectList) async {
    await customGpaBox.put('selectList', selectList);
  }

  /// 获取加权绩点的加权比例数据
  ///
  /// 返回值：
  /// - Map<String, double>: key为grade.id，value为加权比例（默认1.0）
  Map<String, double> getWeightedGpa() {
    final data = customGpaBox.get('weightedGpa') as Map?;
    if (data == null) {
      return {};
    }
    return Map<String, double>.from(
      data.map(
        (key, value) => MapEntry(key.toString(), (value as num).toDouble()),
      ),
    );
  }

  /// 保存加权绩点的加权比例数据
  Future<void> setWeightedGpa(Map<String, double> weightedMap) async {
    await customGpaBox.put('weightedGpa', weightedMap);
  }
}
