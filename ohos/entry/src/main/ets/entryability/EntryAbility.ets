import { FlutterAbility, FlutterEngine, MethodChannel, MethodCall, MethodResult } from '@ohos/flutter_ohos';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import { Want, AbilityConstant, wantConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { formBindingData, formProvider } from '@kit.FormKit';
import { picker, fileIo, fileUri } from '@kit.CoreFileKit';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import notificationManager from '@ohos.notificationManager';
import { calendarManager } from '@kit.CalendarKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import reminderAgentManager from '@ohos.reminderAgentManager';
import abilityAccessCtrl, { Permissions } from '@ohos.abilityAccessCtrl';
import bundleManager from '@ohos.bundle.bundleManager';
import hilog from '@ohos.hilog';
import preferences from '@ohos.data.preferences';
import { buildCourseFormData, scheduleNextBoundary, refreshLiveMarker, PRECISION_EXACT } from '../widget/CourseStateHelper';
import { buildSimpleCourseFormData, scheduleSimpleBoundary } from '../widget/SimpleCourseStateHelper';
import { HuksVaultHelper } from '../widget/HuksVaultHelper';

const DOMAIN = 0x0000;
const TAG = 'HelechronNative';
const CHANNEL_NAME = 'top.celechron.helechron/native';
const PERMISSION_READ_CALENDAR = 'ohos.permission.READ_CALENDAR';
const PERMISSION_WRITE_CALENDAR = 'ohos.permission.WRITE_CALENDAR';
const DEFAULT_REMINDER_MINUTES = 15;
const MAX_AGENT_REMINDERS = 30;
const ALARM_HORIZON_MS = 7 * 24 * 60 * 60 * 1000;

interface CalendarEventPayload {
  uid: string;
  summary: string;
  description: string;
  location: string;
  startTime: number;
  endTime: number;
}

interface AddEventResult {
  added: number;
  firstError: string;
}

interface WidgetRouteParams {
  target: string;
}

interface PickedTextFile {
  name: string;
  content: string;
}

interface SharedUriCandidate {
  uri: string;
  title: string;
}

export default class EntryAbility extends FlutterAbility {
  private methodChannel: MethodChannel | null = null;
  private samplePayload: CalendarEventPayload | null = null;
  private pendingRoute: string = '';
  private pendingSharedFiles: Array<Record<string, Object>> = [];
  private sharedFileSeq: number = 0;
  private windowStage: window.WindowStage | null = null;

  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine);
    GeneratedPluginRegistrant.registerWith(flutterEngine);

    this.methodChannel = new MethodChannel(
      flutterEngine.getDartExecutor().getBinaryMessenger(),
      CHANNEL_NAME
    );

    this.methodChannel.setMethodCallHandler({
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        this.handleMethodCall(call, result);
      }
    });

    // 初始化 AppStorage：从持久化存储恢复底栏样式
    this.initAppStorageFromPrefs();

    // 监听原生底栏 Tab 切换事件并转发给 Flutter
    try {
      this.context.eventHub.on('bottomBarTabChanged', (data: Object) => {
        const index = typeof data === 'number' ? data : 0;
        hilog.info(DOMAIN, TAG, `bottomBarTabChanged: index=${index}`);
        this.methodChannel?.invokeMethod('onNativeTabChanged', { index: index });
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `eventHub.on bottomBarTabChanged failed: ${JSON.stringify(e)}`);
    }

    // 监听返回手势事件并转发给 Flutter 处理（Flutter 侧在根页面时会主动调用 exitApp 原生通道退出）
    try {
      this.context.eventHub.on('EVENT_BACK_PRESS', () => {
        hilog.info(DOMAIN, TAG, 'EVENT_BACK_PRESS received, forwarding onBackPressed to Flutter');
        this.methodChannel?.invokeMethod('onBackPressed', null);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `eventHub.on EVENT_BACK_PRESS failed: ${JSON.stringify(e)}`);
    }

    // 监听应用内播放器关闭事件并同步通知 Flutter 收起卡片内嵌播放槽
    try {
      this.context.eventHub.on('inAppVideoClosed', () => {
        this.methodChannel?.invokeMethod('onInAppVideoClosed', null);
      });
      this.context.eventHub.on('inAppVideoPipChanged', (active: boolean) => {
        this.methodChannel?.invokeMethod('onInAppVideoPipChanged', { active: active === true });
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `eventHub.on inAppVideoClosed failed: ${JSON.stringify(e)}`);
    }

    // 冷启动时若由小组件拉起，记录目标路由，等待 Dart 侧主动领取
    this.captureRouteFromWant(this.launchWant);
    // 冷启动时若由系统分享面板拉起，立即转存受临时授权保护的分享文件
    this.captureSharedFilesFromWant(this.launchWant);
  }

  private async initAppStorageFromPrefs(): Promise<void> {
    try {
      const prefs = await this.getWidgetPrefs();
      const floatingRaw = (await prefs.get('bottomBarFloating', '0')) as string;
      const immersiveRaw = (await prefs.get('bottomBarImmersiveLight', '0')) as string;
      const levelRaw = (await prefs.get('bottomBarMaterialLevel', 10)) as number;
      const primaryHexRaw = (await prefs.get('themePrimaryHex', '')) as string;
      const floating = floatingRaw === '1';
      const immersiveLight = immersiveRaw === '1' && floating;
      const materialLevel = typeof levelRaw === 'number' ? levelRaw : 10;
      const themePrimaryHex = typeof primaryHexRaw === 'string' ? primaryHexRaw : '';
      AppStorage.setOrCreate('bottomBarFloating', floating);
      AppStorage.setOrCreate('bottomBarImmersiveLight', immersiveLight);
      AppStorage.setOrCreate('bottomBarMaterialLevel', materialLevel);
      AppStorage.setOrCreate('themePrimaryHex', themePrimaryHex);
      AppStorage.setOrCreate('bottomBarCurrentTab', 0);
      AppStorage.setOrCreate('bottomBarHidden', false);
      AppStorage.setOrCreate('inAppVideoVisible', false);
      AppStorage.setOrCreate('inAppVideoPipActive', false);
      AppStorage.setOrCreate('inAppVideoUrl', '');
      AppStorage.setOrCreate('inAppVideoTitle', '智云课堂');
      hilog.info(DOMAIN, TAG, `initAppStorageFromPrefs: floating=${floating}, immersiveLight=${immersiveLight}, materialLevel=${materialLevel}`);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `initAppStorageFromPrefs failed: ${JSON.stringify(e)}`);
      AppStorage.setOrCreate('bottomBarFloating', false);
      AppStorage.setOrCreate('bottomBarImmersiveLight', false);
      AppStorage.setOrCreate('bottomBarMaterialLevel', 10);
      AppStorage.setOrCreate('themePrimaryHex', '');
      AppStorage.setOrCreate('bottomBarCurrentTab', 0);
      AppStorage.setOrCreate('bottomBarHidden', false);
      AppStorage.setOrCreate('inAppVideoVisible', false);
      AppStorage.setOrCreate('inAppVideoPipActive', false);
      AppStorage.setOrCreate('inAppVideoUrl', '');
      AppStorage.setOrCreate('inAppVideoTitle', '智云课堂');
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    super.onNewWant(want, launchParam);
    this.captureRouteFromWant(want);
    // 热启动时 Flutter 引擎已就绪，直接推送给 Dart
    this.flushPendingRoute();
    // 热启动时若由系统分享面板传入文件，转存至沙箱并通知 Dart 弹出作业选择框
    this.captureSharedFilesFromWant(want);
    // 同时直接把小组件刷新到最新状态
    this.pushAllWidgets();
  }

  onForeground(): void {
    super.onForeground();
    this.pushAllWidgets();
  }

  onBackground(): void {
    super.onBackground();
    // 应用退到后台（例如用户从小组件打开应用后返回桌面）时立即刷新小组件，
    // 不依赖 Dart 定时器（此时可能已被系统挂起）。
    this.pushAllWidgets();
  }

  onDestroy(): void {
    super.onDestroy();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.windowStage = windowStage;
    super.onWindowStageCreate(windowStage);
  }

  /// 直接由原生把课程与付款码小组件刷新到最新状态（不经过 Dart）。
  private async pushAllWidgets(): Promise<void> {
    try {
      const prefs = await this.getWidgetPrefs(true);
      const courseIds = ((await prefs.get('course_form_ids', '')) as string)
        .split(',').filter(id => id.length > 0);
      if (courseIds.length > 0) {
        refreshLiveMarker(prefs);
        const bindingData = formBindingData.createFormBindingData(buildCourseFormData(prefs, PRECISION_EXACT));
        for (const id of courseIds) {
          formProvider.updateForm(id, bindingData).catch((err: BusinessError) => {
            hilog.warn(DOMAIN, TAG, `pushAllWidgets course failed for ${id}: ${err.message}`);
          });
        }
      }

      const simpleCourseIds = ((await prefs.get('simple_course_form_ids', '')) as string)
        .split(',').filter(id => id.length > 0);
      if (simpleCourseIds.length > 0) {
        const simpleBindingData = formBindingData.createFormBindingData(buildSimpleCourseFormData(prefs));
        for (const id of simpleCourseIds) {
          formProvider.updateForm(id, simpleBindingData).catch((err: BusinessError) => {
            hilog.warn(DOMAIN, TAG, `pushAllWidgets simpleCourse failed for ${id}: ${err.message}`);
          });
        }
      }

      const payIds = ((await prefs.get('payment_form_ids', '')) as string)
        .split(',').filter(id => id.length > 0);
      if (payIds.length > 0) {
        const code = (await prefs.get('paymentCode', '')) as string;
        const name = (await prefs.get('displayName', '付款码')) as string;
        const payData: Record<string, string> = {
          'paymentCode': code,
          'displayName': name,
          'hasCode': code.length > 0 ? '1' : '0'
        };
        const payBinding = formBindingData.createFormBindingData(payData);
        for (const id of payIds) {
          formProvider.updateForm(id, payBinding).catch((err: BusinessError) => {
            hilog.warn(DOMAIN, TAG, `pushAllWidgets payment failed for ${id}: ${err.message}`);
          });
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `pushAllWidgets failed: ${JSON.stringify(e)}`);
    }
  }

  private captureRouteFromWant(want: Want): void {
    const params = want.parameters;
    if (!params) {
      return;
    }
    const target = params['target'] as string;
    if (target === undefined || target === null || target.length === 0) {
      return;
    }
    // 桌面小组件放大付款码：若由旧小组件拉起 EntryAbility，转发给独立的 EnlargedQRAbility 处理
    if (target === 'enlarged_qr') {
      const code = (params['paymentCode'] as string) || '';
      try {
        const qrWant: Want = {
          bundleName: this.context.abilityInfo.bundleName,
          abilityName: 'EnlargedQRAbility',
          parameters: {
            target: 'enlarged_qr',
            paymentCode: code
          }
        };
        this.context.startAbility(qrWant).catch((err: BusinessError) => {
          hilog.warn(DOMAIN, TAG, `start EnlargedQRAbility failed: ${err.message}`);
        });
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `startAbility EnlargedQRAbility exception: ${JSON.stringify(e)}`);
      }
      return;
    }
    this.pendingRoute = target;
    hilog.info(DOMAIN, TAG, `captured widget route: ${target}`);
  }

  private flushPendingRoute(): void {
    if (this.methodChannel === null || this.pendingRoute.length === 0) {
      return;
    }
    const route = this.pendingRoute;
    this.pendingRoute = '';
    const params: WidgetRouteParams = { target: route };
    try {
      this.methodChannel.invokeMethod('onWidgetRoute', params);
      hilog.info(DOMAIN, TAG, `pushed widget route: ${route}`);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, `push widget route failed: ${JSON.stringify(err)}`);
    }
  }

  private consumePendingRoute(result: MethodResult): void {
    const route = this.pendingRoute;
    this.pendingRoute = '';
    hilog.info(DOMAIN, TAG, `consumePendingRoute: ${route}`);
    result.success(route);
  }

  private consumePendingSharedFiles(result: MethodResult): void {
    const items = this.pendingSharedFiles;
    this.pendingSharedFiles = [];
    hilog.info(DOMAIN, TAG, `consumePendingSharedFiles: count=${items.length}`);
    result.success(items);
  }

  private sanitizeStagedFileName(rawName: string, fallbackIndex: number): string {
    let cleaned = rawName.trim().replace(/[\\/:*?"<>|\r\n]/g, '_').trim();
    if (cleaned.length === 0) {
      cleaned = `shared_attachment_${fallbackIndex + 1}`;
    }
    return cleaned;
  }

  private resolveStagedFileName(rawUri: string, preferredTitle: string, fallbackIndex: number): string {
    let uriLeaf = rawUri;
    const qIdx = uriLeaf.indexOf('?');
    if (qIdx >= 0) {
      uriLeaf = uriLeaf.substring(0, qIdx);
    }
    const slashIdx = uriLeaf.lastIndexOf('/');
    if (slashIdx >= 0) {
      uriLeaf = uriLeaf.substring(slashIdx + 1);
    }
    try {
      uriLeaf = decodeURIComponent(uriLeaf);
    } catch (_) {
      // ignore invalid percent encoding
    }
    uriLeaf = uriLeaf.trim();
    const dotIdx = uriLeaf.lastIndexOf('.');
    const uriExt = dotIdx > 0 ? uriLeaf.substring(dotIdx) : '';

    const cleanTitle = preferredTitle.trim();
    if (uriLeaf.length > 0 && dotIdx > 0 && !/^\d+$/.test(uriLeaf.substring(0, dotIdx))) {
      return this.sanitizeStagedFileName(uriLeaf, fallbackIndex);
    }
    if (cleanTitle.length > 0) {
      const titleDot = cleanTitle.lastIndexOf('.');
      const combined = (titleDot <= 0 && uriExt.length > 0)
        ? `${cleanTitle}${uriExt}`
        : cleanTitle;
      return this.sanitizeStagedFileName(combined, fallbackIndex);
    }
    if (uriLeaf.length > 0) {
      return this.sanitizeStagedFileName(uriLeaf, fallbackIndex);
    }
    return `homework_file_${fallbackIndex + 1}`;
  }

  private pruneStaleHomeworkCache(baseDir: string, maxAgeMs: number = 24 * 60 * 60 * 1000): void {
    try {
      const now = Date.now();
      const entries = fileIo.listFileSync(baseDir);
      for (let i = 0; i < entries.length; i++) {
        const entryPath = `${baseDir}/${entries[i]}`;
        try {
          const stat = fileIo.statSync(entryPath);
          const mtimeMs = stat.mtime > 1e12 ? stat.mtime : stat.mtime * 1000;
          if (now - mtimeMs > maxAgeMs) {
            if (stat.isDirectory()) {
              fileIo.rmdirSync(entryPath);
            } else {
              fileIo.unlinkSync(entryPath);
            }
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 将外部选择器或系统分享传入的临时授权 URI 分块流式转存至应用缓存目录，
  /// 返回 { name, size, path }，避免 30MB~300MB 大附件通过 MethodChannel 传字节数组引发内存暴涨或截断。
  private async stageUriToHomeworkCache(
    rawUri: string,
    preferredTitle: string,
    subFolder: string,
    maxBytes: number
  ): Promise<Record<string, Object> | null> {
    const srcFile = await fileIo.open(rawUri, fileIo.OpenMode.READ_ONLY);
    try {
      const stat = await fileIo.stat(srcFile.fd);
      if (stat.size <= 0 || stat.size > maxBytes) {
        hilog.warn(DOMAIN, TAG, `stageUriToHomeworkCache: invalid size ${stat.size} for ${rawUri}`);
        return null;
      }
      this.sharedFileSeq = (this.sharedFileSeq + 1) % 1000000;
      const fileName = this.resolveStagedFileName(rawUri, preferredTitle, this.sharedFileSeq);
      const baseDir = `${this.context.cacheDir}/${subFolder}`;
      try {
        await fileIo.mkdir(baseDir);
      } catch (_) {
        // already exists
      }
      this.pruneStaleHomeworkCache(baseDir);
      const slotDir = `${baseDir}/${Date.now()}_${this.sharedFileSeq}`;
      try {
        await fileIo.mkdir(slotDir);
      } catch (_) {
        // already exists
      }
      const stagedPath = `${slotDir}/${fileName}`;
      const dstFile = await fileIo.open(
        stagedPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
      );
      try {
        const chunkSize = 64 * 1024;
        const buf = new ArrayBuffer(chunkSize);
        while (true) {
          const readLen = await fileIo.read(srcFile.fd, buf);
          if (readLen <= 0) {
            break;
          }
          await fileIo.write(dstFile.fd, buf, { length: readLen });
        }
      } finally {
        await fileIo.close(dstFile);
      }
      const item: Record<string, Object> = {
        'name': fileName,
        'size': stat.size,
        'path': stagedPath
      };
      return item;
    } finally {
      await fileIo.close(srcFile);
    }
  }

  private async captureSharedFilesFromWant(want: Want): Promise<void> {
    if (!want) {
      return;
    }
    const params = want.parameters;
    if (params && typeof params['target'] === 'string' && (params['target'] as string).length > 0) {
      return;
    }
    const action = want.action || '';
    const hasShareAction = action === 'ohos.want.action.sendData' || action === 'ohos.want.action.viewData';
    const rawWantUri = (want.uri || '').trim();
    if (!hasShareAction && (rawWantUri.length === 0 || rawWantUri.indexOf('celechron://') === 0)) {
      return;
    }

    const candidates: Array<SharedUriCandidate> = [];
    const seenUris: Array<string> = [];
    const pushCandidate = (u: string, title: string): void => {
      const trimmed = (u || '').trim();
      if (trimmed.length === 0 || trimmed.indexOf('celechron://') === 0) {
        return;
      }
      if (seenUris.indexOf(trimmed) < 0) {
        seenUris.push(trimmed);
        candidates.push({ uri: trimmed, title: title || '' });
      }
    };

    try {
      const sharedData: systemShare.SharedData = await systemShare.getSharedData(want);
      const records: Array<systemShare.SharedRecord> = sharedData.getRecords();
      for (let i = 0; i < records.length; i++) {
        const rec = records[i];
        if (rec && rec.uri && rec.uri.length > 0) {
          pushCandidate(rec.uri, rec.title || '');
        }
      }
    } catch (shareErr) {
      hilog.info(DOMAIN, TAG, `getSharedData fallback to want.uri/parameters: ${JSON.stringify(shareErr)}`);
    }

    if (candidates.length === 0) {
      if (rawWantUri.length > 0) {
        pushCandidate(rawWantUri, '');
      }
      if (params) {
        const streamParam = params['ability.params.stream'];
        if (typeof streamParam === 'string') {
          pushCandidate(streamParam, '');
        } else if (Array.isArray(streamParam)) {
          const arr = streamParam as Array<Object>;
          for (let i = 0; i < arr.length; i++) {
            const val = arr[i];
            if (typeof val === 'string') {
              pushCandidate(val, '');
            }
          }
        }
      }
    }

    if (candidates.length === 0) {
      return;
    }

    const maxBytes = 300 * 1024 * 1024;
    let stagedCount = 0;
    for (let i = 0; i < candidates.length; i++) {
      const c = candidates[i];
      try {
        const staged = await this.stageUriToHomeworkCache(
          c.uri,
          c.title,
          'shared_homework',
          maxBytes
        );
        if (staged !== null) {
          this.pendingSharedFiles.push(staged);
          stagedCount++;
        }
      } catch (stageErr) {
        hilog.error(DOMAIN, TAG, `captureSharedFilesFromWant failed for ${c.uri}: ${JSON.stringify(stageErr)}`);
      }
    }

    if (stagedCount > 0 && this.methodChannel !== null) {
      try {
        this.methodChannel.invokeMethod('onSharedFilesAvailable', {
          count: this.pendingSharedFiles.length
        });
        hilog.info(DOMAIN, TAG, `notified Dart onSharedFilesAvailable, totalPending=${this.pendingSharedFiles.length}`);
      } catch (notifyErr) {
        hilog.warn(DOMAIN, TAG, `notify onSharedFilesAvailable failed: ${JSON.stringify(notifyErr)}`);
      }
    }
  }

  /// 打开系统文档选择器读取一个文本文件（JSON 备份 / iCal 日程导入）。
  /// 选择器自带临时读取授权，无需存储权限；用户取消时返回空内容，
  /// Dart 侧以 content 为空判定取消。
  private async pickTextFile(result: MethodResult): Promise<void> {
    try {
      const documentSelectOptions = new picker.DocumentSelectOptions();
      documentSelectOptions.maxSelectNumber = 1;
      const documentPicker = new picker.DocumentViewPicker();
      const uris: Array<string> = await documentPicker.select(documentSelectOptions);
      if (uris.length === 0) {
        const cancelled: PickedTextFile = { name: '', content: '' };
        result.success(cancelled);
        return;
      }
      const uri = uris[0];
      const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      try {
        const stat = await fileIo.stat(file.fd);
        const maxBytes = 20 * 1024 * 1024;
        if (stat.size <= 0 || stat.size > maxBytes) {
          hilog.warn(DOMAIN, TAG, `pickTextFile: invalid file size ${stat.size}`);
          result.error('PICK_FILE_ERROR', '文件为空或超过 20MB，无法导入', null);
          return;
        }
        const buffer = new ArrayBuffer(stat.size);
        await fileIo.read(file.fd, buffer);
        const textDecoder = util.TextDecoder.create('utf-8');
        const content = textDecoder.decodeToString(new Uint8Array(buffer));
        let name = uri;
        const slashIndex = uri.lastIndexOf('/');
        if (slashIndex >= 0) {
          name = uri.substring(slashIndex + 1);
        }
        try {
          name = decodeURIComponent(name);
        } catch (e) {
          // 文件名不是合法百分号编码时保留原样
        }
        hilog.info(DOMAIN, TAG, `pickTextFile: picked ${name}, ${stat.size} bytes`);
        const picked: PickedTextFile = { name: name, content: content };
        result.success(picked);
      } finally {
        await fileIo.close(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `pickTextFile failed: ${JSON.stringify(err)}`);
      result.error('PICK_FILE_ERROR', JSON.stringify(err), null);
    }
  }

  /// 打开系统文档选择器选择任意文件（作业提交附件用）。
  /// 流式转存至沙箱缓存目录并返回 { name, size, path }，支持大体积作业附件。
  private async pickAnyFile(result: MethodResult): Promise<void> {
    try {
      const documentSelectOptions = new picker.DocumentSelectOptions();
      documentSelectOptions.maxSelectNumber = 1;
      const documentPicker = new picker.DocumentViewPicker();
      const uris: Array<string> = await documentPicker.select(documentSelectOptions);
      if (uris.length === 0) {
        result.success(null);
        return;
      }
      const maxBytes = 300 * 1024 * 1024;
      const staged = await this.stageUriToHomeworkCache(uris[0], '', 'picked_homework', maxBytes);
      if (staged === null) {
        result.error('PICK_FILE_ERROR', '文件为空或超过 300MB，无法选择', null);
        return;
      }
      hilog.info(DOMAIN, TAG, `pickAnyFile: staged ${staged['name']}, ${staged['size']} bytes`);
      result.success(staged);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `pickAnyFile failed: ${JSON.stringify(err)}`);
      result.error('PICK_FILE_ERROR', JSON.stringify(err), null);
    }
  }

  /// 打开系统文档选择器选择任意文件（作业提交附件用，支持一次多选）。
  /// 流式转存至沙箱缓存目录并返回 [{ name, size, path }, ...]，避免大文件跨通道传输字节卡顿。
  private async pickAnyFiles(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const maxArg = call.argument('maxCount') as number;
      const maxSelectNumber = (typeof maxArg === 'number' && maxArg > 0) ? maxArg : 10;
      const documentSelectOptions = new picker.DocumentSelectOptions();
      documentSelectOptions.maxSelectNumber = maxSelectNumber;
      const documentPicker = new picker.DocumentViewPicker();
      const uris: Array<string> = await documentPicker.select(documentSelectOptions);
      if (uris === null || uris === undefined || uris.length === 0) {
        result.success([]);
        return;
      }
      const filesList: Array<Record<string, Object>> = [];
      const maxBytes = 300 * 1024 * 1024;
      for (const uri of uris) {
        try {
          const staged = await this.stageUriToHomeworkCache(uri, '', 'picked_homework', maxBytes);
          if (staged !== null) {
            hilog.info(DOMAIN, TAG, `pickAnyFiles: staged ${staged['name']}, ${staged['size']} bytes`);
            filesList.push(staged);
          }
        } catch (fileErr) {
          hilog.error(DOMAIN, TAG, `pickAnyFiles: error staging file ${uri}: ${JSON.stringify(fileErr)}`);
        }
      }
      result.success(filesList);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `pickAnyFiles failed: ${JSON.stringify(err)}`);
      result.error('PICK_FILE_ERROR', JSON.stringify(err), null);
    }
  }

  private async loadPickedDirUriMap(): Promise<Record<string, string>> {
    try {
      const prefs = await this.getWidgetPrefs();
      const raw = await prefs.get('picked_dir_uri_map', '{}') as string;
      if (raw && raw.length > 0) {
        return JSON.parse(raw) as Record<string, string>;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `loadPickedDirUriMap failed: ${JSON.stringify(e)}`);
    }
    return {};
  }

  private normalizeDirKey(rawPath: string): string {
    const trimmed = rawPath.trim();
    if (trimmed.length > 1 && trimmed.endsWith('/')) {
      return trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  private resolvePathFromUri(rawUri: string): string {
    try {
      const resolved = new fileUri.FileUri(rawUri).path;
      if (resolved && resolved.length > 0) {
        return this.normalizeDirKey(resolved);
      }
    } catch (convErr) {
      hilog.warn(DOMAIN, TAG, `FileUri path convert fallback: ${JSON.stringify(convErr)}`);
    }
    return this.normalizeDirKey(rawUri);
  }

  private async savePickedDirUriMapping(displayPath: string, rawUri: string): Promise<void> {
    try {
      const map = await this.loadPickedDirUriMap();
      const normKey = this.normalizeDirKey(displayPath);
      map[normKey] = rawUri;
      if (displayPath !== normKey) {
        map[displayPath] = rawUri;
      }
      const prefs = await this.getWidgetPrefs();
      await prefs.put('picked_dir_uri_map', JSON.stringify(map));
      await prefs.flush();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `savePickedDirUriMapping failed: ${JSON.stringify(e)}`);
    }
  }

  private buildWriteCandidates(targetDir: string, mappedUri: string, fileName: string): Array<string> {
    const candidates: Array<string> = [];
    const pushUnique = (val: string): void => {
      if (val.length > 0 && candidates.indexOf(val) < 0) {
        candidates.push(val);
      }
    };
    const trimmedDir = this.normalizeDirKey(targetDir);
    if (trimmedDir.indexOf('/') === 0) {
      pushUnique(`${trimmedDir}/${fileName}`);
    }
    if (mappedUri.length > 0) {
      const trimmedUri = mappedUri.endsWith('/') ? mappedUri.substring(0, mappedUri.length - 1) : mappedUri;
      const encodedUri = `${trimmedUri}/${encodeURIComponent(fileName)}`;
      try {
        const resolvedFilePath = new fileUri.FileUri(encodedUri).path;
        if (resolvedFilePath && resolvedFilePath.length > 0) {
          pushUnique(resolvedFilePath);
        }
      } catch (_) {
        // ignore
      }
      pushUnique(encodedUri);
      pushUnique(`${trimmedUri}/${fileName}`);
    }
    return candidates;
  }

  private async probeDirectoryWritable(dirPath: string, rawUri: string): Promise<boolean> {
    const probeName = `.helechron_probe_${Date.now()}.tmp`;
    const candidates = this.buildWriteCandidates(dirPath, rawUri, probeName);
    for (const candidate of candidates) {
      try {
        const f = await fileIo.open(
          candidate,
          fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
        );
        await fileIo.close(f);
        try {
          const unlinkTarget = candidate.indexOf('file://') === 0
            ? this.resolvePathFromUri(candidate)
            : candidate;
          await fileIo.unlink(unlinkTarget);
        } catch (_) {
          // ignore probe cleanup error
        }
        return true;
      } catch (probeErr) {
        hilog.warn(DOMAIN, TAG, `probeDirectoryWritable candidate ${candidate} failed: ${JSON.stringify(probeErr)}`);
      }
    }
    return false;
  }

  /// 通过 HarmonyOS 官方 DocumentPickerMode.DOWNLOAD 获取公共下载目录（Download/<bundleName>）的直接读写授权。
  /// 该模式免去逐文件“另存为”弹窗，授权后可直接创建并写入多个文件且在系统文件管理器“下载”中可见。
  private async authorizeDownloadPublicDir(): Promise<string | null> {
    try {
      const saveOptions = new picker.DocumentSaveOptions();
      saveOptions.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
      const documentPicker = new picker.DocumentViewPicker(this.context);
      const uris: Array<string> = await documentPicker.save(saveOptions);
      if (uris && uris.length > 0 && uris[0].length > 0) {
        const rawUri = uris[0];
        const dirPath = this.resolvePathFromUri(rawUri);
        await this.savePickedDirUriMapping(dirPath, rawUri);
        try {
          const prefs = await this.getWidgetPrefs();
          await prefs.put('ohos_download_public_dir', dirPath);
          await prefs.flush();
        } catch (_) {
          // ignore
        }
        hilog.info(DOMAIN, TAG, `authorizeDownloadPublicDir succeeded: path=${dirPath}, uri=${rawUri}`);
        return dirPath;
      }
      return null;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, `authorizeDownloadPublicDir failed: ${JSON.stringify(err)}`);
      return null;
    }
  }

  /// 选择可稳定直接写入的保存文件夹：
  /// - 2in1 桌面设备支持 DocumentSelectMode.FOLDER 目录级写入授权，选中后立即探针校验可写性；
  /// - 手机/平板端鸿蒙安全沙箱限制 FOLDER 模式直接创建新文件，直接使用官方 DocumentPickerMode.DOWNLOAD
  ///   授权公共下载目录，避免下载完成后再次弹出系统“另存为”保存文件夹窗口。
  private async pickDirectory(result: MethodResult): Promise<void> {
    let isTwoInOne = false;
    try {
      isTwoInOne = deviceInfo.deviceType === '2in1';
    } catch (_) {
      isTwoInOne = false;
    }

    if (isTwoInOne) {
      try {
        const selectOptions = new picker.DocumentSelectOptions();
        selectOptions.selectMode = picker.DocumentSelectMode.FOLDER;
        selectOptions.maxSelectNumber = 1;
        const documentPicker = new picker.DocumentViewPicker(this.context);
        const uris: Array<string> = await documentPicker.select(selectOptions);
        if (!uris || uris.length === 0 || uris[0].length === 0) {
          result.success(null);
          return;
        }
        const rawUri = uris[0];
        const dirPath = this.resolvePathFromUri(rawUri);
        if (await this.probeDirectoryWritable(dirPath, rawUri)) {
          await this.savePickedDirUriMapping(dirPath, rawUri);
          hilog.info(DOMAIN, TAG, `pickDirectory via FOLDER mode (verified writable): path=${dirPath}`);
          result.success(dirPath);
          return;
        }
        hilog.warn(DOMAIN, TAG, `pickDirectory FOLDER not directly writable, falling back to DOWNLOAD dir: ${dirPath}`);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `pickDirectory FOLDER mode failed: ${JSON.stringify(e)}`);
      }
    }

    try {
      const downloadDir = await this.authorizeDownloadPublicDir();
      result.success(downloadDir);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `pickDirectory failed: ${JSON.stringify(err)}`);
      result.error('PICK_DIR_ERROR', this.formatError(err as Object), null);
    }
  }

  private async streamCopyFile(srcPath: string, dstUriOrPath: string): Promise<void> {
    const srcFile = await fileIo.open(srcPath, fileIo.OpenMode.READ_ONLY);
    try {
      const dstFile = await fileIo.open(
        dstUriOrPath,
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
      );
      try {
        const chunkSize = 64 * 1024;
        const buf = new ArrayBuffer(chunkSize);
        while (true) {
          const readBytes = await fileIo.read(srcFile.fd, buf);
          if (readBytes <= 0) {
            break;
          }
          await fileIo.write(dstFile.fd, buf, { length: readBytes });
        }
      } finally {
        await fileIo.close(dstFile);
      }
    } finally {
      await fileIo.close(srcFile);
    }
  }

  private async tryCopyToCandidates(sourcePath: string, candidates: Array<string>): Promise<string | null> {
    for (const candidate of candidates) {
      try {
        await this.streamCopyFile(sourcePath, candidate);
        if (candidate.indexOf('file://') === 0) {
          return this.resolvePathFromUri(candidate);
        }
        return candidate;
      } catch (writeErr) {
        hilog.warn(DOMAIN, TAG, `copyFileToDirectory candidate ${candidate} failed: ${JSON.stringify(writeErr)}`);
      }
    }
    return null;
  }

  /// 将已下载到临时目录的文件通过 @kit.CoreFileKit 直接写入已授权目标目录。
  /// 若重启后 DOWNLOAD 临时权限失效或历史选择了不可直写的外部路径，自动静默续权/落盘至公共 Download 目录，
  /// 绝不在下载完成后再次弹出系统“另存为/选择保存文件夹”窗口。
  private async copyFileToDirectory(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const sourcePath = (call.argument('sourcePath') as string) || '';
      const targetDir = (call.argument('targetDir') as string) || '';
      const fileName = (call.argument('fileName') as string) || 'courseware_file';
      if (sourcePath.length === 0 || targetDir.length === 0) {
        result.success(null);
        return;
      }

      const normTargetDir = this.normalizeDirKey(targetDir);
      const uriMap = await this.loadPickedDirUriMap();
      const mappedUri = uriMap[normTargetDir] || uriMap[targetDir] ||
        (targetDir.indexOf('file://') === 0 ? targetDir : '');

      const directCandidates = this.buildWriteCandidates(normTargetDir, mappedUri, fileName);
      const directSaved = await this.tryCopyToCandidates(sourcePath, directCandidates);
      if (directSaved !== null) {
        result.success(directSaved);
        return;
      }

      // 静默通过 DocumentPickerMode.DOWNLOAD 刷新公共下载目录授权（无文件夹选择弹窗）
      const downloadDir = await this.authorizeDownloadPublicDir();
      if (downloadDir !== null && downloadDir.length > 0) {
        // 若目标目录本身位于公共下载目录内，刷新授权后优先写回原目录
        if (normTargetDir.indexOf(downloadDir) === 0) {
          const retried = await this.tryCopyToCandidates(sourcePath, directCandidates);
          if (retried !== null) {
            result.success(retried);
            return;
          }
        }
        const refreshedMap = await this.loadPickedDirUriMap();
        const downloadUri = refreshedMap[downloadDir] || '';
        const downloadCandidates = this.buildWriteCandidates(downloadDir, downloadUri, fileName);
        const savedInDownload = await this.tryCopyToCandidates(sourcePath, downloadCandidates);
        if (savedInDownload !== null) {
          result.success(savedInDownload);
          return;
        }
      }

      // 最终兜底：写入应用私有课件目录，确保下载不丢失且不二次弹窗
      try {
        const fallbackDir = `${this.context.filesDir}/courseware`;
        try {
          await fileIo.mkdir(fallbackDir);
        } catch (_) {
          // directory may already exist
        }
        const fallbackPath = `${fallbackDir}/${fileName}`;
        await this.streamCopyFile(sourcePath, fallbackPath);
        result.success(fallbackPath);
        return;
      } catch (fallbackErr) {
        hilog.warn(DOMAIN, TAG, `copyFileToDirectory sandbox fallback failed: ${JSON.stringify(fallbackErr)}`);
      }
      result.success(null);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `copyFileToDirectory failed: ${JSON.stringify(err)}`);
      result.success(null);
    }
  }

  /// 拉起系统原生“打开方式”弹窗打开已下载的课件/附件文件
  private async openFileWithSystem(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const filePath = (call.argument('filePath') as string) || '';
      const rawMime = (call.argument('mimeType') as string) || '';
      if (filePath.length === 0) {
        result.success(false);
        return;
      }
      let uri = filePath;
      if (filePath.indexOf('file://') !== 0) {
        uri = filePath.indexOf('/storage/Users/') === 0
          ? `file://docs${filePath}`
          : fileUri.getUriFromPath(filePath);
      }
      const mimeType = rawMime.length > 0 ? rawMime : this.inferMimeType(filePath);
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: uri,
        type: mimeType,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION | wantConstant.Flags.FLAG_AUTH_WRITE_URI_PERMISSION
      };
      try {
        await this.context.startAbility(want);
        result.success(true);
        return;
      } catch (firstErr) {
        hilog.warn(DOMAIN, TAG, `openFileWithSystem primary want failed (${JSON.stringify(firstErr)}), trying wildcard type`);
        const fallbackWant: Want = {
          action: 'ohos.want.action.viewData',
          uri: uri,
          flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION
        };
        await this.context.startAbility(fallbackWant);
        result.success(true);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `openFileWithSystem failed: ${JSON.stringify(err)}`);
      result.success(false);
    }
  }

  /// 调用 HarmonyOS 原生 ShareKit 系统分享面板（支持单文件与多文件批量分享）
  private async shareFiles(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const paths = (call.argument('paths') as Array<string>) || [];
      const subject = ((call.argument('subject') as string) || '').trim();
      if (!paths || paths.length === 0) {
        result.success(false);
        return;
      }

      const resolvedRecords: Array<systemShare.SharedRecord> = [];

      for (let i = 0; i < paths.length; i++) {
        const rawPath = paths[i];
        if (!rawPath || rawPath.length === 0) {
          continue;
        }
        const slashIdx = rawPath.lastIndexOf('/');
        const fileName = slashIdx >= 0 ? rawPath.substring(slashIdx + 1) : rawPath;

        // 公共目录 /storage/Users/... 先尝试复制到应用沙盒 cache 子目录，确保 ShareKit 跨应用临时读取权限可靠生效
        let sandboxPath = rawPath;
        if (rawPath.indexOf('/storage/Users/') === 0) {
          try {
            const shareCacheDir = `${this.context.cacheDir}/ohos_share_batch_${i}`;
            try {
              fileIo.mkdirSync(shareCacheDir);
            } catch (_) {
              // ignore if exists
            }
            const safeLeaf = fileName.length > 0 ? fileName : `file_${i}`;
            const staged = `${shareCacheDir}/${safeLeaf}`;
            await this.streamCopyFile(`file://docs${rawPath}`, staged);
            sandboxPath = staged;
          } catch (stageErr) {
            hilog.warn(DOMAIN, TAG, `shareFiles stage external copy failed: ${JSON.stringify(stageErr)}`);
          }
        }

        let uri = sandboxPath;
        if (sandboxPath.indexOf('file://') !== 0) {
          uri = sandboxPath.indexOf('/storage/Users/') === 0
            ? `file://docs${sandboxPath}`
            : fileUri.getUriFromPath(sandboxPath);
        }

        const dotIdx = fileName.lastIndexOf('.');
        const ext = dotIdx >= 0 ? fileName.substring(dotIdx).toLowerCase() : '';

        let utdTypeId: string = utd.UniformDataType.FILE;
        if (ext.length > 1) {
          try {
            const detected = utd.getUniformDataTypeByFilenameExtension(ext, utd.UniformDataType.FILE);
            if (detected && detected.length > 0 && detected.indexOf('flex.') !== 0) {
              const typeDesc = utd.getTypeDescriptor(detected);
              if (typeDesc && typeDesc.belongsTo(utd.UniformDataType.FILE)) {
                utdTypeId = detected;
              }
            }
          } catch (utdErr) {
            hilog.warn(DOMAIN, TAG, `shareFiles UTD lookup failed for ${ext}: ${JSON.stringify(utdErr)}`);
            utdTypeId = utd.UniformDataType.FILE;
          }
        }

        resolvedRecords.push({
          utd: utdTypeId,
          uri: uri,
          title: fileName.length > 0 ? fileName : (subject.length > 0 ? subject : '课件文件')
        });
      }

      if (resolvedRecords.length === 0) {
        result.success(false);
        return;
      }

      const buildShareData = (forceGenericFileUtd: boolean): systemShare.SharedData => {
        const firstRec: systemShare.SharedRecord = forceGenericFileUtd
          ? {
              utd: utd.UniformDataType.FILE,
              uri: resolvedRecords[0].uri,
              title: resolvedRecords[0].title
            }
          : resolvedRecords[0];
        const data = new systemShare.SharedData(firstRec);
        for (let i = 1; i < resolvedRecords.length; i++) {
          const itemRec: systemShare.SharedRecord = forceGenericFileUtd
            ? {
                utd: utd.UniformDataType.FILE,
                uri: resolvedRecords[i].uri,
                title: resolvedRecords[i].title
              }
            : resolvedRecords[i];
          data.addRecord(itemRec);
        }
        return data;
      };

      const isBatch = resolvedRecords.length > 1;
      hilog.info(DOMAIN, TAG, `shareFiles: launching ShareController with recordCount=${resolvedRecords.length}, isBatch=${isBatch}`);

      try {
        const controller = new systemShare.ShareController(buildShareData(false));
        await controller.show(this.context, {
          selectionMode: isBatch ? systemShare.SelectionMode.BATCH : systemShare.SelectionMode.SINGLE,
          previewMode: isBatch ? systemShare.SharePreviewMode.DEFAULT : systemShare.SharePreviewMode.DETAIL
        });
        result.success(true);
        return;
      } catch (primaryErr) {
        hilog.warn(DOMAIN, TAG, `shareFiles primary show failed: ${JSON.stringify(primaryErr)}`);
        if (isBatch) {
          try {
            // 若某些特定后缀的 UTD 在 BATCH 模式下触发 1003702001，回退统一使用 general.file 类型继续多文件批量分享
            const fallbackController = new systemShare.ShareController(buildShareData(true));
            await fallbackController.show(this.context, {
              selectionMode: systemShare.SelectionMode.BATCH,
              previewMode: systemShare.SharePreviewMode.DEFAULT
            });
            result.success(true);
            return;
          } catch (batchErr) {
            hilog.error(DOMAIN, TAG, `shareFiles uniform-FILE BATCH fallback failed: ${JSON.stringify(batchErr)}`);
          }
        }
      }
      result.success(false);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `shareFiles failed: ${JSON.stringify(err)}`);
      result.success(false);
    }
  }

  /// 检查已保存文件是否仍然存在：确认存在返回 true，确认已删除返回 false，无法因沙箱权限判定返回 null
  private async checkSavedFileExists(call: MethodCall, result: MethodResult): Promise<void> {
    const filePath = ((call.argument('filePath') as string) || '').trim();
    if (filePath.length === 0) {
      result.success(false);
      return;
    }
    let target = filePath;
    if (filePath.indexOf('/storage/Users/') === 0) {
      target = `file://docs${filePath}`;
    }
    try {
      const f = await fileIo.open(target, fileIo.OpenMode.READ_ONLY);
      try {
        const st = await fileIo.stat(f.fd);
        result.success(st.size > 0);
      } finally {
        await fileIo.close(f);
      }
    } catch (err) {
      const be = err as BusinessError;
      if (be && be.code === 13900002) {
        result.success(false);
      } else {
        result.success(null);
      }
    }
  }

  private async copySavedFileToCache(call: MethodCall, result: MethodResult): Promise<void> {
    const filePath = ((call.argument('filePath') as string) || '').trim();
    const destPath = ((call.argument('destPath') as string) || '').trim();
    if (filePath.length === 0 || destPath.length === 0) {
      result.success(false);
      return;
    }
    let srcTarget = filePath;
    if (filePath.indexOf('/storage/Users/') === 0) {
      srcTarget = `file://docs${filePath}`;
    }
    try {
      await this.streamCopyFile(srcTarget, destPath);
      result.success(true);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, `copySavedFileToCache failed: ${JSON.stringify(err)}`);
      result.success(false);
    }
  }

  private inferMimeType(filePath: string): string {
    const lower = filePath.toLowerCase();
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.ppt') || lower.endsWith('.pptx')) return 'application/vnd.ms-powerpoint';
    if (lower.endsWith('.doc') || lower.endsWith('.docx')) return 'application/msword';
    if (lower.endsWith('.xls') || lower.endsWith('.xlsx')) return 'application/vnd.ms-excel';
    if (lower.endsWith('.zip') || lower.endsWith('.rar') || lower.endsWith('.7z')) return 'application/zip';
    if (lower.endsWith('.mp4') || lower.endsWith('.mkv') || lower.endsWith('.mov')) return 'video/mp4';
    if (lower.endsWith('.mp3') || lower.endsWith('.wav') || lower.endsWith('.m4a')) return 'audio/*';
    if (lower.endsWith('.png') || lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/*';
    if (lower.endsWith('.txt') || lower.endsWith('.md') || lower.endsWith('.csv')) return 'text/plain';
    return '*/*';
  }

  /// 在应用内唤起原生 ArkUI Video / ArkWeb 播放器浮层观看智云课堂直播或回放
  private openInAppVideoPlayer(call: MethodCall, result: MethodResult): void {
    try {
      const url = (call.argument('url') as string) || '';
      const title = (call.argument('title') as string) || '智云课堂';
      const livingroomUrl = (call.argument('livingroomUrl') as string) || '';
      const token = (call.argument('token') as string) || '';
      const ssoCookie = (call.argument('ssoCookie') as string) || '';
      const zhiyunCookies = (call.argument('zhiyunCookies') as string) || '';
      const streamsJsonArg = (call.argument('streamsJson') as string) || '[]';
      const isLiveArg = (call.argument('isLive') as boolean) || false;
      const preferWebArg = (call.argument('preferWeb') as boolean) || false;
      const inlineMode = (call.argument('inlineMode') as boolean) || false;
      const inlineLeft = (call.argument('inlineLeft') as number) || 0;
      const inlineTop = (call.argument('inlineTop') as number) || 0;
      const inlineWidth = (call.argument('inlineWidth') as number) || 0;
      const inlineHeight = (call.argument('inlineHeight') as number) || 0;
      const inlineRadius = (call.argument('inlineRadius') as number) || 18;
      if (url.length === 0 && livingroomUrl.length === 0) {
        result.success(false);
        return;
      }
      const prevSeq = (AppStorage.get('inAppVideoSessionSeq') as number) || 0;
      AppStorage.setOrCreate('inAppVideoTitle', title);
      AppStorage.setOrCreate('inAppVideoLivingroomUrl', livingroomUrl);
      AppStorage.setOrCreate('inAppVideoToken', token);
      AppStorage.setOrCreate('inAppVideoSsoCookie', ssoCookie);
      AppStorage.setOrCreate('inAppVideoZhiyunCookies', zhiyunCookies);
      AppStorage.setOrCreate('inAppVideoStreamsJson', streamsJsonArg);
      AppStorage.setOrCreate('inAppVideoIsLive', isLiveArg);
      AppStorage.setOrCreate('inAppVideoPreferWeb', preferWebArg);
      AppStorage.setOrCreate('inAppVideoInline', inlineMode);
      AppStorage.setOrCreate('inAppVideoInlineLeft', inlineLeft);
      AppStorage.setOrCreate('inAppVideoInlineTop', inlineTop);
      AppStorage.setOrCreate('inAppVideoInlineWidth', inlineWidth);
      AppStorage.setOrCreate('inAppVideoInlineHeight', inlineHeight);
      AppStorage.setOrCreate('inAppVideoInlineRadius', inlineRadius);
      AppStorage.setOrCreate('inAppVideoInlineSuspended', false);
      AppStorage.setOrCreate('inAppVideoPipActive', false);
      AppStorage.setOrCreate('inAppVideoUrl', url.length > 0 ? url : livingroomUrl);
      AppStorage.setOrCreate('inAppVideoVisible', true);
      AppStorage.setOrCreate('inAppVideoSessionSeq', prevSeq + 1);
      result.success(true);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `openInAppVideoPlayer failed: ${JSON.stringify(err)}`);
      result.success(false);
    }
  }

  private updateInAppVideoInlineBounds(call: MethodCall, result: MethodResult): void {
    try {
      const left = (call.argument('left') as number) || 0;
      const top = (call.argument('top') as number) || 0;
      const width = (call.argument('width') as number) || 0;
      const height = (call.argument('height') as number) || 0;
      const radius = (call.argument('radius') as number) || 18;
      AppStorage.setOrCreate('inAppVideoInlineLeft', left);
      AppStorage.setOrCreate('inAppVideoInlineTop', top);
      AppStorage.setOrCreate('inAppVideoInlineWidth', width);
      AppStorage.setOrCreate('inAppVideoInlineHeight', height);
      AppStorage.setOrCreate('inAppVideoInlineRadius', radius);
      result.success(true);
    } catch (_) {
      result.success(false);
    }
  }

  private setInAppVideoInlineSuspended(call: MethodCall, result: MethodResult): void {
    try {
      const suspended = (call.argument('suspended') as boolean) || false;
      AppStorage.setOrCreate('inAppVideoInlineSuspended', suspended);
      result.success(true);
    } catch (_) {
      result.success(false);
    }
  }

  private closeInAppVideoPlayer(call: MethodCall, result: MethodResult): void {
    try {
      const preserveIfPip = (call.argument('preserveIfPip') as boolean) || false;
      const pipActive = (AppStorage.get('inAppVideoPipActive') as boolean) || false;
      if (preserveIfPip && pipActive) {
        // 画中画或应用内悬浮小窗播放时，返回上一级页面仅脱离内嵌卡片槽位，保持画中画持续播放
        AppStorage.setOrCreate('inAppVideoInline', false);
        AppStorage.setOrCreate('inAppVideoInlineSuspended', false);
        result.success(true);
        return;
      }
      AppStorage.setOrCreate('inAppVideoInline', false);
      AppStorage.setOrCreate('inAppVideoInlineSuspended', false);
      AppStorage.setOrCreate('inAppVideoPipActive', false);
      AppStorage.setOrCreate('inAppVideoVisible', false);
      result.success(true);
    } catch (_) {
      result.success(false);
    }
  }

  private handleMethodCall(call: MethodCall, result: MethodResult): void {
    hilog.info(DOMAIN, TAG, `Received method call: ${call.method}`);
    switch (call.method) {
      case 'requestNotificationPermission':
        this.requestNotificationPermission(result);
        break;
      case 'showNotification':
        this.showNotification(call, result);
        break;
      case 'cancelNotification':
        this.cancelNotification(call, result);
        break;
      case 'cancelAllNotifications':
        this.cancelAllNotifications(result);
        break;
      case 'isNotificationEnabled':
        this.isNotificationEnabled(result);
        break;
      case 'checkCalendarPermission':
        this.checkCalendarPermission(result);
        break;
      case 'requestCalendarPermission':
        this.requestCalendarPermission(result);
        break;
      case 'syncCalendarEvents':
        this.syncCalendarEvents(call, result);
        break;
      case 'clearCalendarEvents':
        this.clearCalendarEvents(result);
        break;
      case 'hasSyncedCalendar':
        this.hasSyncedCalendar(result);
        break;
      case 'calendarDiagnostics':
        this.calendarDiagnostics(result);
        break;
      case 'calendarSelfTest':
        this.calendarSelfTest(result);
        break;
      case 'setWidgetData':
        this.setWidgetData(call, result);
        break;
      case 'updatePaymentCodeWidget':
        this.updatePaymentCodeWidget(call, result);
        break;
      case 'updateCourseWidget':
        this.updateCourseWidget(call, result);
        break;
      case 'setBottomBarStyle':
        this.setBottomBarStyle(call, result);
        break;
      case 'setCurrentTab':
        this.setCurrentTab(call, result);
        break;
      case 'setBottomBarVisible':
        this.setBottomBarVisible(call, result);
        break;
      case 'setPaymentCredentials':
        this.setPaymentCredentials(call, result);
        break;
      case 'getOrCreateVaultKey':
        this.getOrCreateVaultKey(result);
        break;
      case 'consumePendingRoute':
        this.consumePendingRoute(result);
        break;
      case 'consumePendingSharedFiles':
        this.consumePendingSharedFiles(result);
        break;
      case 'pickTextFile':
        this.pickTextFile(result);
        break;
      case 'pickAnyFile':
        this.pickAnyFile(result);
        break;
      case 'pickAnyFiles':
        this.pickAnyFiles(call, result);
        break;
      case 'pickDirectory':
        this.pickDirectory(result);
        break;
      case 'copyFileToDirectory':
        this.copyFileToDirectory(call, result);
        break;
      case 'openFileWithSystem':
        this.openFileWithSystem(call, result);
        break;
      case 'shareFiles':
        this.shareFiles(call, result);
        break;
      case 'checkSavedFileExists':
        this.checkSavedFileExists(call, result);
        break;
      case 'copySavedFileToCache':
        this.copySavedFileToCache(call, result);
        break;
      case 'openInAppVideoPlayer':
        this.openInAppVideoPlayer(call, result);
        break;
      case 'updateInAppVideoInlineBounds':
        this.updateInAppVideoInlineBounds(call, result);
        break;
      case 'setInAppVideoInlineSuspended':
        this.setInAppVideoInlineSuspended(call, result);
        break;
      case 'closeInAppVideoPlayer':
        this.closeInAppVideoPlayer(call, result);
        break;
      case 'restoreInAppVideoFromPip':
        try {
          this.context.eventHub.emit('inAppVideoRestoreFromPip');
          result.success(true);
        } catch (_) {
          result.success(false);
        }
        break;
      case 'exitApp':
        hilog.info(DOMAIN, TAG, 'exitApp requested from Dart');
        try {
          const pipRunning = (AppStorage.get('inAppVideoPipActive') as boolean) || false;
          if (pipRunning) {
            this.context.moveAbilityToBackground().then(() => {
              result.success(true);
            }).catch((err: BusinessError) => {
              hilog.warn(DOMAIN, TAG, `moveAbilityToBackground failed while PiP active: ${JSON.stringify(err)}`);
              result.success(false);
            });
          } else {
            this.context.terminateSelf().then(() => {
              result.success(true);
            }).catch((err: BusinessError) => {
              hilog.error(DOMAIN, TAG, `terminateSelf failed: ${JSON.stringify(err)}`);
              result.success(false);
            });
          }
        } catch (e) {
          hilog.error(DOMAIN, TAG, `exitApp exception: ${JSON.stringify(e)}`);
          result.success(false);
        }
        break;
      default:
        result.notImplemented();
        break;
    }
  }

  // ==================== Calendar ====================

  private getTokenId(): number {
    const bundleInfo = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
    );
    return bundleInfo.appInfo.accessTokenId;
  }

  private checkCalendarPermission(result: MethodResult): void {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const tokenId = this.getTokenId();
      const readStatus = atManager.checkAccessTokenSync(tokenId, PERMISSION_READ_CALENDAR);
      const writeStatus = atManager.checkAccessTokenSync(tokenId, PERMISSION_WRITE_CALENDAR);
      const granted =
        readStatus === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED &&
        writeStatus === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      hilog.info(DOMAIN, TAG, `checkCalendarPermission: read=${readStatus}, write=${writeStatus}, granted=${granted}`);
      result.success(granted);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `checkCalendarPermission failed: ${JSON.stringify(err)}`);
      result.success(false);
    }
  }

  private requestCalendarPermission(result: MethodResult): void {
    this.doRequestCalendarPermission(result);
  }

  private async doRequestCalendarPermission(result: MethodResult): Promise<void> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const permissions: Array<Permissions> = [
        PERMISSION_READ_CALENDAR,
        PERMISSION_WRITE_CALENDAR,
      ];
      const requestResult = await atManager.requestPermissionsFromUser(this.context, permissions);
      let allGranted = true;
      for (let i = 0; i < requestResult.authResults.length; i++) {
        if (requestResult.authResults[i] !== 0) {
          allGranted = false;
          break;
        }
      }
      hilog.info(DOMAIN, TAG, `requestCalendarPermission: authResults=${JSON.stringify(requestResult.authResults)}, allGranted=${allGranted}`);

      const readStatus = atManager.checkAccessTokenSync(this.getTokenId(), PERMISSION_READ_CALENDAR);
      const writeStatus = atManager.checkAccessTokenSync(this.getTokenId(), PERMISSION_WRITE_CALENDAR);
      hilog.info(DOMAIN, TAG, `requestCalendarPermission: afterRequest read=${readStatus}, write=${writeStatus}`);
      result.success(allGranted);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `requestCalendarPermission failed: ${JSON.stringify(err)}`);
      result.success(false);
    }
  }

  private getCalendarManagerInstance(): calendarManager.CalendarManager {
    return calendarManager.getCalendarManager(this.context);
  }

  private async getTargetCalendar(): Promise<calendarManager.Calendar> {
    const manager = this.getCalendarManagerInstance();
    // 仅写入系统默认日历，确保系统日历 App 一定可见（不创建第三方 LOCAL 账户）
    return await manager.getCalendar();
  }

  private async hasSyncedCalendar(result: MethodResult): Promise<void> {
    try {
      const calendar = await this.getTargetCalendar();
      let found = false;
      try {
        const events = await calendar.getEvents();
        for (let i = 0; i < events.length; i++) {
          const title = events[i].title || '';
          if (title.indexOf('[') === 0) {
            found = true;
            break;
          }
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `hasSyncedCalendar getEvents error: ${JSON.stringify(e)}`);
      }
      hilog.info(DOMAIN, TAG, `hasSyncedCalendar: ${found}`);
      result.success(found);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `hasSyncedCalendar failed: ${JSON.stringify(err)}`);
      result.success(false);
    }
  }

  private async calendarDiagnostics(result: MethodResult): Promise<void> {
    try {
      const calendar = await this.getTargetCalendar();
      const account = calendar.getAccount();
      const events = await calendar.getEvents();
      let ours = 0;
      let sample = '';
      for (let i = 0; i < events.length; i++) {
        const t = events[i].title || '';
        if (t.indexOf('[') === 0) {
          ours++;
          if (sample === '') {
            const d = new Date(events[i].startTime);
            sample = `${t} @ ${d.toISOString()}`;
          }
        }
      }
      const msg = `calendarId=${calendar.id}, account=${account.name}/${account.type}, totalEvents=${events.length}, ourEvents=${ours}, sample=${sample}`;
      hilog.info(DOMAIN, TAG, `calendarDiagnostics: ${msg}`);
      result.success(msg);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `calendarDiagnostics failed: ${JSON.stringify(err)}`);
      result.success(`diagnostics failed: ${JSON.stringify(err)}`);
    }
  }

  private formatError(e: Object): string {
    try {
      const be = e as BusinessError;
      return `code=${be.code},msg=${be.message}`;
    } catch (ignore) {
      return JSON.stringify(e);
    }
  }

  // Flutter-ohos decodes channel maps as Map<string, Object>, not plain objects,
  // so fields must be read with .get() (property access returns undefined).
  private str(m: Map<string, Object>, key: string): string {
    const v = m.get(key);
    if (typeof v === 'string') {
      return v;
    }
    return '';
  }

  private num(m: Map<string, Object>, key: string): number {
    const v = m.get(key);
    if (typeof v === 'number') {
      return v;
    }
    return 0;
  }

  private async calendarSelfTest(result: MethodResult): Promise<void> {
    const steps: string[] = [];
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const tokenId = this.getTokenId();
      const readStatus = atManager.checkAccessTokenSync(tokenId, PERMISSION_READ_CALENDAR);
      const writeStatus = atManager.checkAccessTokenSync(tokenId, PERMISSION_WRITE_CALENDAR);
      steps.push(`perm(r=${readStatus},w=${writeStatus})`);

      const manager = this.getCalendarManagerInstance();
      const calendar = await manager.getCalendar();
      const account = calendar.getAccount();
      steps.push(`cal=${calendar.id}/${account.name}/${account.type}`);

      // Incremental field tests: each variant adds one more field,
      // so the first FAIL pinpoints the offending field.
      const now = Date.now() + 120000;
      const v0: calendarManager.Event = {
        title: 't0', type: calendarManager.EventType.NORMAL, startTime: now, endTime: now + 3600000
      };
      const v1: calendarManager.Event = {
        title: 't1', type: calendarManager.EventType.NORMAL, startTime: now + 1, endTime: now + 3600001, isAllDay: false
      };
      const v2: calendarManager.Event = {
        title: 't2', type: calendarManager.EventType.NORMAL, startTime: now + 2, endTime: now + 3600002, isAllDay: false, reminderTime: [15]
      };
      const v3: calendarManager.Event = {
        title: 't3', type: calendarManager.EventType.NORMAL, startTime: now + 3, endTime: now + 3600003, isAllDay: false, reminderTime: [15], location: { location: 'test-place' }
      };
      const v4: calendarManager.Event = {
        title: 't4', type: calendarManager.EventType.NORMAL, startTime: now + 4, endTime: now + 3600004, isAllDay: false, reminderTime: [15], description: 'test-desc'
      };
      const variants: calendarManager.Event[] = [v0, v1, v2, v3, v4];

      // v5: real data from the first sync payload (Chinese title/desc/location)
      const s = this.samplePayload;
      if (s !== null && s !== undefined) {
        steps.push(`sample:sumLen=${s.summary.length},descLen=${s.description.length},locLen=${s.location.length}`);
        const v5: calendarManager.Event = {
          title: s.summary,
          type: calendarManager.EventType.NORMAL,
          startTime: now + 5,
          endTime: now + 3600005,
          isAllDay: false,
          reminderTime: [15],
          description: s.description
        };
        if (s.location !== null && s.location !== undefined && s.location !== '') {
          v5.location = { location: s.location };
        }
        variants.push(v5);
      }

      // v6: alarm mode uses an empty reminderTime array
      const v6: calendarManager.Event = {
        title: 't6', type: calendarManager.EventType.NORMAL, startTime: now + 6, endTime: now + 3600006, isAllDay: false, reminderTime: []
      };
      variants.push(v6);
      for (let i = 0; i < variants.length; i++) {
        try {
          const id = await calendar.addEvent(variants[i]);
          steps.push(`v${i}=OK(${id})`);
          if (id > 0) {
            try { await calendar.deleteEvents([id]); } catch (delErr) { steps.push(`v${i}del=F(${this.formatError(delErr)})`); }
          }
        } catch (e) {
          steps.push(`v${i}=FAIL(${this.formatError(e)})`);
        }
      }

      const msg = steps.join(' | ');
      hilog.info(DOMAIN, TAG, `calendarSelfTest: ${msg}`);
      result.success(msg);
    } catch (err) {
      const msg = steps.join(' | ') + ` | FATAL: ${this.formatError(err)}`;
      hilog.error(DOMAIN, TAG, `calendarSelfTest: ${msg}`);
      result.success(msg);
    }
  }

  private async enableReminders(calendar: calendarManager.Calendar): Promise<void> {
    try {
      const config: calendarManager.CalendarConfig = { enableReminder: true };
      await calendar.setConfig(config);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, `enableReminders setConfig failed: ${JSON.stringify(err)}`);
    }
  }

  private async deleteOwnedEvents(calendar: calendarManager.Calendar): Promise<number> {
    let deleted = 0;
    try {
      const events = await calendar.getEvents();
      const ids: number[] = [];
      for (let i = 0; i < events.length; i++) {
        const id = events[i].id;
        const title = events[i].title || '';
        if (id !== undefined && id !== null && title.indexOf('[') === 0) {
          ids.push(id);
        }
      }
      if (ids.length > 0) {
        await calendar.deleteEvents(ids);
        deleted = ids.length;
      }
      hilog.info(DOMAIN, TAG, `deleteOwnedEvents: deleted ${deleted} previously synced events`);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, `deleteOwnedEvents failed: ${JSON.stringify(err)}`);
    }
    return deleted;
  }

  private async addEventConcurrent(
    calendar: calendarManager.Calendar,
    events: calendarManager.Event[]
  ): Promise<AddEventResult> {
    let added = 0;
    let failed = 0;
    let firstError = '';
    // Serial write: the calendar service rejects overlapping addEvent calls
    // (self-test proved a single serial addEvent succeeds with the same fields).
    const chunkSize = 1;
    for (let start = 0; start < events.length; start += chunkSize) {
      const end = Math.min(start + chunkSize, events.length);
      const tasks: Promise<void>[] = [];
      for (let i = start; i < end; i++) {
        const ev = events[i];
        const task = calendar.addEvent(ev)
          .then((id: number): void => {
            if (id > 0) {
              added++;
            } else {
              failed++;
              if (firstError === '') {
                firstError = `addEvent returned id=${id}`;
              }
              hilog.error(DOMAIN, TAG, `addEvent: invalid id=${id} for title=${ev.title}`);
            }
          })
          .catch((e: Object): void => {
            failed++;
            const errStr = this.formatError(e);
            if (firstError === '') {
              firstError = errStr;
            }
            hilog.error(DOMAIN, TAG, `addEvent failed: ${errStr}`);
          });
        tasks.push(task);
      }
      await Promise.all(tasks);
    }
    hilog.info(DOMAIN, TAG, `addEventConcurrent: added=${added}, failed=${failed}, firstError=${firstError}`);
    const res: AddEventResult = { added: added, firstError: firstError };
    return res;
  }

  private async updateAlarmReminders(
    payloads: CalendarEventPayload[],
    reminderMinutes: number
  ): Promise<void> {
    try {
      await reminderAgentManager.cancelAllReminders();
    } catch (cancelErr) {
      hilog.warn(DOMAIN, TAG, `cancelAllReminders failed: ${JSON.stringify(cancelErr)}`);
    }
    const now = Date.now();
    let published = 0;
    for (let i = 0; i < payloads.length && published < MAX_AGENT_REMINDERS; i++) {
      const payload = payloads[i];
      if (payload.startTime <= 0) {
        continue;
      }
      const triggerMs = payload.startTime - reminderMinutes * 60 * 1000;
      if (triggerMs <= now) {
        continue;
      }
      if (triggerMs - now > ALARM_HORIZON_MS) {
        continue;
      }
      const trigger = new Date(triggerMs);
      const reminder: reminderAgentManager.ReminderRequestCalendar = {
        reminderType: reminderAgentManager.ReminderType.REMINDER_TYPE_CALENDAR,
        dateTime: {
          year: trigger.getFullYear(),
          month: trigger.getMonth() + 1,
          day: trigger.getDate(),
          hour: trigger.getHours(),
          minute: trigger.getMinutes(),
          second: 0
        },
        title: payload.summary,
        content: payload.description,
        notificationId: published,
        ringDuration: 5,
        snoozeTimes: 0
      };
      try {
        await reminderAgentManager.publishReminder(reminder);
        published++;
      } catch (pubErr) {
        hilog.error(DOMAIN, TAG, `publishReminder failed: ${JSON.stringify(pubErr)}`);
      }
    }
    hilog.info(DOMAIN, TAG, `updateAlarmReminders: published ${published} alarm reminders`);
  }

  private syncCalendarEvents(call: MethodCall, result: MethodResult): void {
    const rawList = call.argument('events') as Map<string, Object>[];
    if (rawList === null || rawList === undefined || rawList.length === 0) {
      hilog.info(DOMAIN, TAG, 'syncCalendarEvents: no events to sync');
      result.success(0);
      return;
    }
    // Convert decoded Map<string, Object> entries into typed payloads.
    const payloads: CalendarEventPayload[] = [];
    for (let i = 0; i < rawList.length; i++) {
      const m = rawList[i];
      const payload: CalendarEventPayload = {
        uid: this.str(m, 'uid'),
        summary: this.str(m, 'summary'),
        description: this.str(m, 'description'),
        location: this.str(m, 'location'),
        startTime: this.num(m, 'startTime'),
        endTime: this.num(m, 'endTime')
      };
      payloads.push(payload);
    }
    hilog.info(DOMAIN, TAG, `syncCalendarEvents: decoded ${payloads.length} payloads, firstTitle=${payloads[0].summary}`);
    const reminderMinutesRaw = call.argument('reminderMinutes') as number;
    const reminderMinutes =
      (reminderMinutesRaw !== null && reminderMinutesRaw !== undefined && reminderMinutesRaw > 0)
        ? reminderMinutesRaw
        : DEFAULT_REMINDER_MINUTES;
    const useAlarm = call.argument('useAlarm') === true;
    hilog.info(DOMAIN, TAG, `syncCalendarEvents: ${payloads.length} events, reminder=${reminderMinutes}min, useAlarm=${useAlarm}`);
    this.doCalendarSync(payloads, reminderMinutes, useAlarm, result);
  }

  private async doCalendarSync(
    payloads: CalendarEventPayload[],
    reminderMinutes: number,
    useAlarm: boolean,
    result: MethodResult
  ): Promise<void> {
    try {
      this.samplePayload = payloads[0];
      const calendar = await this.getTargetCalendar();
      await this.enableReminders(calendar);

      // 清理上次本应用写入的日程（按标题前缀 "[" 识别，仅删自己的）
      const cleaned = await this.deleteOwnedEvents(calendar);

      const events: calendarManager.Event[] = [];
      let skipped = 0;
      for (let i = 0; i < payloads.length; i++) {
        const payload = payloads[i];
        if (payload.startTime <= 0 || payload.endTime <= 0 || payload.endTime <= payload.startTime) {
          skipped++;
          continue;
        }
        const event: calendarManager.Event = {
          type: calendarManager.EventType.NORMAL,
          title: payload.summary,
          startTime: payload.startTime,
          endTime: payload.endTime,
          isAllDay: false,
          reminderTime: useAlarm ? [] : [reminderMinutes]
        };
        if (payload.location !== null && payload.location !== undefined && payload.location !== '') {
          event.location = { location: payload.location };
        }
        if (payload.description !== null && payload.description !== undefined && payload.description !== '') {
          event.description = payload.description;
        }
        events.push(event);
      }
      hilog.info(DOMAIN, TAG, `doCalendarSync: ${events.length} valid events, ${skipped} skipped, cleaned=${cleaned}`);
      const addResult = await this.addEventConcurrent(calendar, events);
      const added = addResult.added;

      // 回读校验：统计默认日历中本应用写入的日程数量
      let verified = 0;
      try {
        const after = await calendar.getEvents();
        for (let i = 0; i < after.length; i++) {
          const t = after[i].title || '';
          if (t.indexOf('[') === 0) {
            verified++;
          }
        }
      } catch (verifyErr) {
        hilog.warn(DOMAIN, TAG, `verify getEvents failed: ${JSON.stringify(verifyErr)}`);
      }
      hilog.info(DOMAIN, TAG, `doCalendarSync: added=${added}, verifiedInCalendar=${verified}`);

      if (useAlarm) {
        await this.updateAlarmReminders(payloads, reminderMinutes);
      }

      if (added === 0 && events.length > 0) {
        const detail = `added=0, verified=${verified}, firstError=${addResult.firstError}, validEvents=${events.length}, skipped=${skipped}`;
        result.error('CALENDAR_SYNC_FAILED', detail, null);
        return;
      }
      result.success(verified > 0 ? verified : added);
    } catch (err) {
      const detail = JSON.stringify(err);
      hilog.error(DOMAIN, TAG, `doCalendarSync failed: ${detail}`);
      result.error('CALENDAR_SYNC_FAILED', detail, null);
    }
  }

  private clearCalendarEvents(result: MethodResult): void {
    this.doClearCalendarEvents(result);
  }

  private async doClearCalendarEvents(result: MethodResult): Promise<void> {
    try {
      const calendar = await this.getTargetCalendar();
      // 仅删除本应用写入的日程，绝不动用户的日历账户
      const deleted = await this.deleteOwnedEvents(calendar);

      try {
        await reminderAgentManager.cancelAllReminders();
      } catch (cancelErr) {
        hilog.warn(DOMAIN, TAG, `cancelAllReminders failed: ${JSON.stringify(cancelErr)}`);
      }

      hilog.info(DOMAIN, TAG, `doClearCalendarEvents completed, deleted ${deleted} events`);
      result.success(deleted);
    } catch (err) {
      hilog.error(DOMAIN, TAG, `doClearCalendarEvents failed: ${JSON.stringify(err)}`);
      result.success(0);
    }
  }

  // ==================== Notifications ====================

  private requestNotificationPermission(result: MethodResult): void {
    notificationManager.requestEnableNotification(this.context)
      .then(() => {
        hilog.info(DOMAIN, TAG, 'Notification permission granted or requested');
        result.success(true);
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, `requestEnableNotification failed: ${JSON.stringify(err)}`);
        result.success(false);
      });
  }

  private isNotificationEnabled(result: MethodResult): void {
    notificationManager.isNotificationEnabled()
      .then((enabled: boolean) => {
        result.success(enabled);
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, `isNotificationEnabled failed: ${JSON.stringify(err)}`);
        result.success(false);
      });
  }

  private showNotification(call: MethodCall, result: MethodResult): void {
    const id: number = call.argument('id') ?? 0;
    const title: string = call.argument('title') ?? '';
    const text: string = call.argument('text') ?? '';
    const additionalText: string = call.argument('additionalText') ?? '';

    const notificationRequest: notificationManager.NotificationRequest = {
      id: id,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: title,
          text: text,
          additionalText: additionalText
        }
      }
    };

    notificationManager.publish(notificationRequest)
      .then(() => {
        hilog.info(DOMAIN, TAG, `Notification published successfully, id: ${id}`);
        result.success(true);
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, `Failed to publish notification: ${JSON.stringify(err)}`);
        result.success(false);
      });
  }

  private cancelNotification(call: MethodCall, result: MethodResult): void {
    const id: number = call.argument('id') ?? 0;
    notificationManager.cancel(id)
      .then(() => {
        result.success(true);
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, `Failed to cancel notification: ${JSON.stringify(err)}`);
        result.success(false);
      });
  }

  private cancelAllNotifications(result: MethodResult): void {
    notificationManager.cancelAll()
      .then(() => {
        result.success(true);
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, `Failed to cancel all notifications: ${JSON.stringify(err)}`);
        result.success(false);
      });
  }

  // ==================== Widget ====================

  private widgetPrefsName = 'helechron_widget_data';
  private widgetPrefs: preferences.Preferences | null = null;

  private async getWidgetPrefs(forceReload: boolean = false): Promise<preferences.Preferences> {
    if (forceReload) {
      try {
        preferences.removePreferencesFromCacheSync(getContext(this), this.widgetPrefsName);
        this.widgetPrefs = null;
      } catch (_) {}
    }
    if (this.widgetPrefs === null) {
      this.widgetPrefs = await preferences.getPreferences(
        getContext(this),
        this.widgetPrefsName
      );
    }
    return this.widgetPrefs;
  }

  private async setWidgetData(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const key = call.argument('key') as string;
      const value = call.argument('value') as string;
      if (key === null || key === undefined || key === '') {
        result.success(false);
        return;
      }
      const prefs = await this.getWidgetPrefs();
      await prefs.put(key, value);
      await prefs.flush();
      hilog.info(DOMAIN, TAG, `setWidgetData: key=${key}, value=${(value !== null && value !== undefined) ? value.substring(0, 50) : ''}`);
      result.success(true);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `setWidgetData failed: ${JSON.stringify(e)}`);
      result.success(false);
    }
  }

  private resolveWidgetAccentHex(prefs: preferences.Preferences): string {
    const raw = ((prefs.getSync('themePrimaryHex', '#007AFF') as string) || '#007AFF').trim().replace('#', '');
    if (/^[0-9a-fA-F]{6}$/.test(raw)) {
      return `#${raw.toUpperCase()}`;
    }
    if (/^[0-9a-fA-F]{8}$/.test(raw)) {
      return `#${raw.substring(2).toUpperCase()}`;
    }
    return '#007AFF';
  }

  private async pushAllWidgetsThemeAndCourse(prefs: preferences.Preferences, scheduleBoundaries: boolean): Promise<void> {
    const formIdsStr = (await prefs.get('course_form_ids', '')) as string;
    if (formIdsStr.length > 0) {
      const formIds = formIdsStr.split(',').filter(id => id.length > 0);
      const data = buildCourseFormData(prefs, PRECISION_EXACT);
      const bindingData = formBindingData.createFormBindingData(data);
      for (const id of formIds) {
        formProvider.updateForm(id, bindingData).catch((err: BusinessError) => {
          hilog.warn(DOMAIN, TAG, `updateForm course failed for ${id}: ${err.message}`);
        });
        if (scheduleBoundaries) {
          scheduleNextBoundary(id, prefs);
        }
      }
    }

    const simpleIdsStr = (await prefs.get('simple_course_form_ids', '')) as string;
    if (simpleIdsStr.length > 0) {
      const simpleIds = simpleIdsStr.split(',').filter(id => id.length > 0);
      const simpleData = buildSimpleCourseFormData(prefs);
      const simpleBinding = formBindingData.createFormBindingData(simpleData);
      for (const id of simpleIds) {
        formProvider.updateForm(id, simpleBinding).catch((err: BusinessError) => {
          hilog.warn(DOMAIN, TAG, `updateForm simpleCourse failed for ${id}: ${err.message}`);
        });
        if (scheduleBoundaries) {
          scheduleSimpleBoundary(id, prefs);
        }
      }
    }
  }

  private async updatePaymentCodeWidget(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const code = (call.argument('paymentCode') as string) || '';
      const name = (call.argument('displayName') as string) || '付款码';
      const prefs = await this.getWidgetPrefs(true);
      await prefs.put('paymentCode', code);
      await prefs.put('displayName', name);
      await prefs.put('hasCode', code.length > 0 ? '1' : '0');
      await prefs.flush();

      // 主动推送到当前所有付款码小组件
      const formIdsStr = (await prefs.get('payment_form_ids', '')) as string;
      if (formIdsStr.length > 0) {
        const formIds = formIdsStr.split(',').filter(id => id.length > 0);
        const data: Record<string, string> = {
          'paymentCode': code,
          'displayName': name,
          'accentColor': this.resolveWidgetAccentHex(prefs),
          'hasCode': code.length > 0 ? '1' : '0'
        };
        const bindingData = formBindingData.createFormBindingData(data);
        for (const id of formIds) {
          formProvider.updateForm(id, bindingData).catch((err: BusinessError) => {
            hilog.warn(DOMAIN, TAG, `updateForm payment failed for ${id}: ${err.message}`);
          });
        }
      }
      result.success(true);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `updatePaymentCodeWidget failed: ${JSON.stringify(e)}`);
      result.success(false);
    }
  }

  private async updateCourseWidget(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const coursesJson = (call.argument('coursesJson') as string) || '';
      const leadArg = call.argument('leadWindowMinutes') as number;
      const leadWindowMinutes = typeof leadArg === 'number' ? leadArg : 120;

      const prefs = await this.getWidgetPrefs();
      // Dart 侧高频推送说明应用存活，续期存活标记以启用精确倒计时
      refreshLiveMarker(prefs);
      const prevJson = (await prefs.get('coursesJson', '')) as string;
      const prevLead = (await prefs.get('leadWindowMinutes', -1)) as number;
      const changed = prevJson !== coursesJson || prevLead !== leadWindowMinutes;
      if (changed) {
        await prefs.put('coursesJson', coursesJson);
        await prefs.put('leadWindowMinutes', leadWindowMinutes);
        await prefs.flush();
      }

      await this.pushAllWidgetsThemeAndCourse(prefs, changed);
      result.success(true);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `updateCourseWidget failed: ${JSON.stringify(e)}`);
      result.success(false);
    }
  }

  private async getOrCreateVaultKey(result: MethodResult): Promise<void> {
    try {
      const key = await HuksVaultHelper.getOrCreateVaultKey(this.context);
      result.success(key);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `getOrCreateVaultKey failed: ${JSON.stringify(e)}`);
      result.success(null);
    }
  }

  /// 保存校园卡鉴权凭据，供付款码小组件与放大页在原生侧直接取码及过期自动重登。
  private async setPaymentCredentials(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const synjonesAuth = (call.argument('synjonesAuth') as string) || '';
      const eCardAccount = (call.argument('eCardAccount') as string) || '';
      const username = (call.argument('username') as string) || '';
      const password = (call.argument('password') as string) || '';
      const clear = call.argument('clear') === true;
      const prefs = await this.getWidgetPrefs(true);
      if (clear) {
        await prefs.put('synjonesAuth', '');
        await prefs.put('eCardAccount', '');
        await prefs.put('zjuUsername', '');
        await prefs.delete('zjuPassword');
        await prefs.delete('zjuPasswordEnc');
        await prefs.put('paymentCode', '');
        await prefs.put('hasCode', '0');
        await prefs.flush();
        result.success(true);
        return;
      }
      if (synjonesAuth.length > 0) {
        await prefs.put('synjonesAuth', synjonesAuth);
      }
      if (eCardAccount.length > 0) {
        await prefs.put('eCardAccount', eCardAccount);
      }
      if (username.length > 0) {
        await prefs.put('zjuUsername', username);
      }
      if (password.length > 0) {
        const encrypted = await HuksVaultHelper.encryptString(password);
        await prefs.put('zjuPasswordEnc', encrypted);
        await prefs.delete('zjuPassword');
      }
      await prefs.flush();
      hilog.info(DOMAIN, TAG, 'setPaymentCredentials: stored (HUKS encrypted)');
      result.success(true);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `setPaymentCredentials failed: ${JSON.stringify(e)}`);
      result.success(false);
    }
  }

  private async setBottomBarStyle(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const floating = call.argument('floating') === true;
      const immersiveLight = call.argument('immersiveLight') === true;
      const levelArg = call.argument('materialLevel') as number;
      const materialLevel = typeof levelArg === 'number' ? levelArg : 10;
      const primaryHexArg = call.argument('primaryColorHex') as string | undefined;
      const prefs = await this.getWidgetPrefs();
      const prevPrimaryHex = (await prefs.get('themePrimaryHex', '')) as string;
      await prefs.put('bottomBarFloating', floating ? '1' : '0');
      await prefs.put('bottomBarImmersiveLight', immersiveLight ? '1' : '0');
      await prefs.put('bottomBarMaterialLevel', materialLevel);
      let primaryChanged = false;
      if (typeof primaryHexArg === 'string' && primaryHexArg.length > 0) {
        primaryChanged = prevPrimaryHex !== primaryHexArg;
        await prefs.put('themePrimaryHex', primaryHexArg);
        AppStorage.setOrCreate('themePrimaryHex', primaryHexArg);
      }
      await prefs.flush();
      if (primaryChanged) {
        await this.pushAllWidgetsThemeAndCourse(prefs, false);
        const payIdsStr = (await prefs.get('payment_form_ids', '')) as string;
        if (payIdsStr.length > 0) {
          const payIds = payIdsStr.split(',').filter(id => id.length > 0);
          const code = (await prefs.get('paymentCode', '')) as string;
          const name = (await prefs.get('displayName', '付款码')) as string;
          const payBinding = formBindingData.createFormBindingData({
            'paymentCode': code,
            'displayName': name,
            'accentColor': this.resolveWidgetAccentHex(prefs),
            'hasCode': code.length > 0 ? '1' : '0'
          });
          for (const pid of payIds) {
            formProvider.updateForm(pid, payBinding).catch(() => {});
          }
        }
      }
      AppStorage.setOrCreate('bottomBarFloating', floating);
      AppStorage.setOrCreate('bottomBarImmersiveLight', immersiveLight && floating);
      AppStorage.setOrCreate('bottomBarMaterialLevel', materialLevel);
      hilog.info(DOMAIN, TAG, `setBottomBarStyle: floating=${floating}, immersiveLight=${immersiveLight}, materialLevel=${materialLevel}`);
      result.success(true);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `setBottomBarStyle failed: ${JSON.stringify(e)}`);
      result.success(false);
    }
  }

  private setCurrentTab(call: MethodCall, result: MethodResult): void {
    try {
      const indexArg: Object = call.argument('index') as Object;
      const index: number = typeof indexArg === 'number' ? Math.max(0, Math.min(4, Math.floor(indexArg))) : 0;
      AppStorage.setOrCreate('bottomBarCurrentTab', index);
      result.success(true);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `setCurrentTab failed: ${JSON.stringify(e)}`);
      result.success(false);
    }
  }

  /// 弹出 Flutter 模态窗口时隐藏原生底栏，避免遮挡弹窗底部。
  private setBottomBarVisible(call: MethodCall, result: MethodResult): void {
    try {
      const visible = call.argument('visible') === true;
      AppStorage.setOrCreate('bottomBarHidden', !visible);
      hilog.info(DOMAIN, TAG, `setBottomBarVisible: visible=${visible}`);
      result.success(true);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `setBottomBarVisible failed: ${JSON.stringify(e)}`);
      result.success(false);
    }
  }
}
