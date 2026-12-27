import Flutter
import UIKit
import Security
import AVKit
import AVFoundation
import SafariServices
import UniformTypeIdentifiers
import MobileCoreServices
import workmanager_apple
import UserNotifications
#if canImport(WidgetKit)
import WidgetKit
#endif

private final class ZhiyunAVPlayerViewController: AVPlayerViewController {
  override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
    return [.landscapeLeft, .landscapeRight, .portrait]
  }

  override var shouldAutorotate: Bool {
    return true
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, AVPlayerViewControllerDelegate, UIDocumentPickerDelegate {
  private var widgetChannel: FlutterMethodChannel?
  private var pendingRoute: String?
  private var pendingSharedFiles: [[String: Any]] = []
  private var recentSharedUrlTimestamps: [String: TimeInterval] = [:]
  private var documentInteractionController: UIDocumentInteractionController?
  private weak var presentingVideoHostController: UIViewController?
  private var activePipPlayerController: AVPlayerViewController?
  private var activeItemStatusObservation: NSKeyValueObservation?
  private var pendingDirPickResult: FlutterResult?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // 后台刷新（成绩变动 / DDL 提醒）
    WorkmanagerPlugin.registerPeriodicTask(
      withIdentifier: "top.celechron.aelechron.backgroundScholarFetch",
      frequency: NSNumber(value: 15 * 60))
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    // 前台通知展示
    UNUserNotificationCenter.current().delegate = self

    setupWidgetMethodChannel()

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }

  private func setupWidgetMethodChannel() {
    guard let controller = window?.rootViewController as? FlutterViewController else {
      return
    }
    let widgetChannel = FlutterMethodChannel(
      name: "top.celechron.celechron/widget",
      binaryMessenger: controller.binaryMessenger
    )
    self.widgetChannel = widgetChannel
    widgetChannel.setMethodCallHandler { [weak self] (call, result) in
      let defaults = UserDefaults(suiteName: "group.top.celechron.aelechron") ?? UserDefaults.standard
      switch call.method {
      case "updateCourseWidget":
        if let args = call.arguments as? [String: Any] {
          if let json = args["coursesJson"] as? String {
            defaults.set(json, forKey: "coursesJson")
          }
          if let lead = args["leadWindowMinutes"] as? Int {
            defaults.set(lead, forKey: "leadWindowMinutes")
          }
        }
        #if canImport(WidgetKit)
        if #available(iOS 14.0, *) {
          WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
        result(true)

      case "updatePaymentCodeWidget":
        if let args = call.arguments as? [String: Any] {
          if let code = args["paymentCode"] as? String {
            defaults.set(code, forKey: "paymentCode")
          }
          if let name = args["displayName"] as? String {
            defaults.set(name, forKey: "displayName")
          }
        }
        #if canImport(WidgetKit)
        if #available(iOS 14.0, *) {
          WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
        result(true)

      case "setWidgetData":
        if let args = call.arguments as? [String: Any],
           let key = args["key"] as? String,
           let value = args["value"] as? String {
          defaults.set(value, forKey: key)
        }
        result(true)

      case "consumePendingRoute":
        let route = self?.pendingRoute
        self?.pendingRoute = nil
        result(route)

      case "consumePendingSharedFiles":
        let files = self?.pendingSharedFiles ?? []
        self?.pendingSharedFiles.removeAll()
        result(files)

      case "getOrCreateVaultKey":
        result(self?.getOrCreateVaultKey())

      case "openFileWithSystem":
        if let args = call.arguments as? [String: Any],
           let filePath = args["filePath"] as? String,
           !filePath.isEmpty {
          let ok = self?.openFileWithSystem(filePath: filePath, controller: controller) ?? false
          result(ok)
        } else {
          result(false)
        }

      case "openInAppVideoPlayer":
        if let args = call.arguments as? [String: Any],
           let urlStr = args["url"] as? String,
           !urlStr.isEmpty {
          let token = args["token"] as? String
          let zhiyunCookies = args["zhiyunCookies"] as? String
          let livingroomUrl = args["livingroomUrl"] as? String
          let isLive = args["isLive"] as? Bool ?? false
          let preferWeb = args["preferWeb"] as? Bool ?? false
          let rawStreams = args["streams"] as? [[String: Any]] ?? []
          let streamUrls = rawStreams.compactMap { ($0["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
          let ok = self?.openInAppVideoPlayer(
            urlStr: urlStr,
            streamUrls: streamUrls,
            livingroomUrl: livingroomUrl,
            token: token,
            zhiyunCookies: zhiyunCookies,
            isLive: isLive,
            preferWeb: preferWeb,
            controller: controller
          ) ?? false
          result(ok)
        } else {
          result(false)
        }

      case "pickDirectory":
        self?.presentNativeDirectoryPicker(controller: controller, result: result)

      case "copyFileToDirectory":
        if let args = call.arguments as? [String: Any],
           let sourcePath = args["sourcePath"] as? String,
           let targetDir = args["targetDir"] as? String,
           let fileName = args["fileName"] as? String {
          result(self?.copyFileToPickedDirectory(sourcePath: sourcePath, targetDir: targetDir, fileName: fileName))
        } else {
          result(nil)
        }

      case "shareFiles":
        if let args = call.arguments as? [String: Any],
           let paths = args["paths"] as? [String], !paths.isEmpty {
          let subject = (args["subject"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          let text = (args["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          let ok = self?.shareFilesNative(paths: paths, subject: subject, text: text, controller: controller) ?? false
          result(ok)
        } else {
          result(false)
        }

      case "checkSavedFileExists":
        if let args = call.arguments as? [String: Any],
           let filePath = args["filePath"] as? String {
          result(self?.checkSavedFileExistsNative(filePath: filePath))
        } else {
          result(false)
        }

      case "copySavedFileToCache":
        if let args = call.arguments as? [String: Any],
           let filePath = args["filePath"] as? String,
           let destPath = args["destPath"] as? String {
          result(self?.copySavedFileToCacheNative(filePath: filePath, destPath: destPath) ?? false)
        } else {
          result(false)
        }

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func presentNativeDirectoryPicker(controller: UIViewController, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      self.pendingDirPickResult?(nil)
      self.pendingDirPickResult = result
      let picker: UIDocumentPickerViewController
      if #available(iOS 14.0, *) {
        picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder], asCopy: false)
      } else {
        picker = UIDocumentPickerViewController(documentTypes: [kUTTypeFolder as String], in: .open)
      }
      picker.allowsMultipleSelection = false
      picker.delegate = self
      var presenter: UIViewController = controller
      while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
        presenter = presented
      }
      presenter.present(picker, animated: true)
    }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let callback = pendingDirPickResult
    pendingDirPickResult = nil
    guard let url = urls.first else {
      callback?(nil)
      return
    }
    let started = url.startAccessingSecurityScopedResource()
    defer {
      if started {
        url.stopAccessingSecurityScopedResource()
      }
    }
    if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
      let key = "pickedDirBookmark_\(url.path)"
      UserDefaults.standard.set(bookmark, forKey: key)
    }
    callback?(url.path)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let callback = pendingDirPickResult
    pendingDirPickResult = nil
    callback?(nil)
  }

  private func copyFileToPickedDirectory(sourcePath: String, targetDir: String, fileName: String) -> String? {
    let srcUrl = URL(fileURLWithPath: sourcePath)
    guard FileManager.default.fileExists(atPath: srcUrl.path) else {
      return nil
    }
    var dirUrl = URL(fileURLWithPath: targetDir)
    let key = "pickedDirBookmark_\(targetDir)"
    if let bookmark = UserDefaults.standard.data(forKey: key) {
      var stale = false
      if let resolved = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
        dirUrl = resolved
      }
    }
    let started = dirUrl.startAccessingSecurityScopedResource()
    defer {
      if started {
        dirUrl.stopAccessingSecurityScopedResource()
      }
    }
    let dstUrl = dirUrl.appendingPathComponent(fileName)
    do {
      if FileManager.default.fileExists(atPath: dstUrl.path) {
        try FileManager.default.removeItem(at: dstUrl)
      }
      try FileManager.default.copyItem(at: srcUrl, to: dstUrl)
      return dstUrl.path
    } catch {
      return nil
    }
  }

  private func resolveBookmarkedFileAccess(filePath: String) -> (url: URL, scopedDir: URL?)? {
    let rawUrl: URL
    if filePath.hasPrefix("file://"), let parsed = URL(string: filePath) {
      rawUrl = parsed
    } else {
      rawUrl = URL(fileURLWithPath: filePath)
    }
    if FileManager.default.fileExists(atPath: rawUrl.path) {
      return (rawUrl, nil)
    }
    let parentDir = rawUrl.deletingLastPathComponent().path
    let key = "pickedDirBookmark_\(parentDir)"
    if let bookmark = UserDefaults.standard.data(forKey: key) {
      var stale = false
      if let dirUrl = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
        return (dirUrl.appendingPathComponent(rawUrl.lastPathComponent), dirUrl)
      }
    }
    return nil
  }

  private func checkSavedFileExistsNative(filePath: String) -> Bool? {
    let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return false }
    if FileManager.default.fileExists(atPath: trimmed) {
      let attrs = try? FileManager.default.attributesOfItem(atPath: trimmed)
      let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
      return size > 0
    }
    if let resolved = resolveBookmarkedFileAccess(filePath: trimmed), let scoped = resolved.scopedDir {
      let started = scoped.startAccessingSecurityScopedResource()
      defer {
        if started { scoped.stopAccessingSecurityScopedResource() }
      }
      if FileManager.default.fileExists(atPath: resolved.url.path) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return size > 0
      }
      return false
    }
    let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? ""
    let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path ?? ""
    let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path ?? ""
    let inSandbox = (!docsDir.isEmpty && trimmed.hasPrefix(docsDir)) ||
      (!supportDir.isEmpty && trimmed.hasPrefix(supportDir)) ||
      (!cacheDir.isEmpty && trimmed.hasPrefix(cacheDir))
    return inSandbox ? false : nil
  }

  private func copySavedFileToCacheNative(filePath: String, destPath: String) -> Bool {
    if filePath.isEmpty || destPath.isEmpty { return false }
    let dstUrl = URL(fileURLWithPath: destPath)
    let parent = dstUrl.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

    let srcInfo = resolveBookmarkedFileAccess(filePath: filePath)
    let srcUrl = srcInfo?.url ?? URL(fileURLWithPath: filePath)
    let started = srcInfo?.scopedDir?.startAccessingSecurityScopedResource() ?? false
    defer {
      if started { srcInfo?.scopedDir?.stopAccessingSecurityScopedResource() }
    }
    guard FileManager.default.fileExists(atPath: srcUrl.path) else {
      return false
    }
    do {
      if srcUrl.standardizedFileURL == dstUrl.standardizedFileURL {
        return true
      }
      if FileManager.default.fileExists(atPath: dstUrl.path) {
        try FileManager.default.removeItem(at: dstUrl)
      }
      try FileManager.default.copyItem(at: srcUrl, to: dstUrl)
      return FileManager.default.fileExists(atPath: dstUrl.path)
    } catch {
      return false
    }
  }

  private func shareFilesNative(paths: [String], subject: String, text: String, controller: UIViewController) -> Bool {
    var fileUrls: [URL] = []
    for raw in paths {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { continue }
      let url = trimmed.hasPrefix("file://") ? (URL(string: trimmed) ?? URL(fileURLWithPath: trimmed)) : URL(fileURLWithPath: trimmed)
      if FileManager.default.fileExists(atPath: url.path) {
        fileUrls.append(url)
      }
    }
    guard !fileUrls.isEmpty else { return false }

    var activityItems: [Any] = fileUrls
    if !text.isEmpty {
      activityItems.append(text)
    }

    DispatchQueue.main.async {
      var presenter: UIViewController = controller
      while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
        presenter = presented
      }
      let activityVC = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
      if !subject.isEmpty {
        activityVC.setValue(subject, forKey: "subject")
      }
      if let pop = activityVC.popoverPresentationController {
        pop.sourceView = presenter.view
        pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
        pop.permittedArrowDirections = []
      }
      presenter.present(activityVC, animated: true)
    }
    return true
  }

  private func openFileWithSystem(filePath: String, controller: UIViewController) -> Bool {
    let fileUrl: URL
    if filePath.hasPrefix("file://"), let parsed = URL(string: filePath) {
      fileUrl = parsed
    } else {
      fileUrl = URL(fileURLWithPath: filePath)
    }
    guard FileManager.default.fileExists(atPath: fileUrl.path) else {
      return false
    }
    DispatchQueue.main.async { [weak self] in
      let docController = UIDocumentInteractionController(url: fileUrl)
      self?.documentInteractionController = docController
      if !docController.presentOptionsMenu(from: controller.view.bounds, in: controller.view, animated: true) {
        let activityVC = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
        if let pop = activityVC.popoverPresentationController {
          pop.sourceView = controller.view
          pop.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1, height: 1)
        }
        controller.present(activityVC, animated: true)
      }
    }
    return true
  }

  private func isDirectStreamUrl(_ rawUrl: String) -> Bool {
    let lower = rawUrl.lowercased()
    if lower.contains("livingroom") {
      return false
    }
    return lower.contains(".mp4") || lower.contains(".m3u8") || lower.contains(".ts")
  }

  private func buildPhpSerializedToken(_ token: String) -> String {
    let raw = token.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty { return "" }
    let byteLen = raw.lengthOfBytes(using: .utf8)
    let serialized = "a:2:{i:0;s:6:\"_token\";i:1;s:\(byteLen):\"\(raw)\";}"
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.~")
    return serialized.addingPercentEncoding(withAllowedCharacters: allowed) ?? serialized
  }

  private func appendTokenToUrl(_ rawUrl: String, token: String?) -> String {
    let tk = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if tk.isEmpty || rawUrl.isEmpty || rawUrl.contains("token=") || rawUrl.contains("_token=") {
      return rawUrl
    }
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.~")
    let encoded = tk.addingPercentEncoding(withAllowedCharacters: allowed) ?? tk
    if let hashIdx = rawUrl.firstIndex(of: "#") {
      let base = String(rawUrl[..<hashIdx])
      let hash = String(rawUrl[hashIdx...])
      let sep = base.contains("?") ? "&" : "?"
      return "\(base)\(sep)token=\(encoded)\(hash)"
    }
    let sep = rawUrl.contains("?") ? "&" : "?"
    return "\(rawUrl)\(sep)token=\(encoded)"
  }

  private func openInAppVideoPlayer(
    urlStr: String,
    streamUrls: [String] = [],
    livingroomUrl: String? = nil,
    token: String? = nil,
    zhiyunCookies: String? = nil,
    isLive: Bool = false,
    preferWeb: Bool = false,
    controller: UIViewController
  ) -> Bool {
    var candidates: [URL] = []
    if !preferWeb {
      var seen = Set<String>()
      func addCandidate(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isDirectStreamUrl(trimmed), seen.insert(trimmed).inserted,
              let parsed = URL(string: trimmed) else { return }
        candidates.append(parsed)
      }
      streamUrls.forEach(addCandidate)
      addCandidate(urlStr)
    }

    let rawFallback = (livingroomUrl?.isEmpty == false ? livingroomUrl : nil) ?? urlStr
    let fallbackStr = appendTokenToUrl(rawFallback, token: token)
    guard !candidates.isEmpty || URL(string: fallbackStr) != nil else {
      return false
    }

    func makePlayerItem(for streamUrl: URL) -> AVPlayerItem {
      var headers = [
        "Referer": "https://classroom.zju.edu.cn/",
        "Origin": "https://classroom.zju.edu.cn"
      ]
      let lowerStream = streamUrl.absoluteString.lowercased()
      let isSelfSignedLiveCdn = lowerStream.contains("livepgc.cmc.zju.edu.cn") || lowerStream.contains("auth_key=")
      if !isSelfSignedLiveCdn, let tk = token, !tk.isEmpty {
        if let jar = zhiyunCookies, !jar.isEmpty {
          headers["Cookie"] = jar
        } else {
          let phpCookie = self.buildPhpSerializedToken(tk)
          headers["Cookie"] = "_token=\(phpCookie); token=\(tk)"
        }
        headers["Authorization"] = "Bearer \(tk)"
      }
      let asset = AVURLAsset(url: streamUrl, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
      return AVPlayerItem(asset: asset)
    }

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if !candidates.isEmpty {
        do {
          let session = AVAudioSession.sharedInstance()
          try session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
          try session.setActive(true)
        } catch {
          // ignore audio session warning
        }
        let playerVC = ZhiyunAVPlayerViewController()
        let player = AVPlayer()
        playerVC.player = player
        playerVC.allowsPictureInPicturePlayback = true
        if #available(iOS 14.2, *) {
          playerVC.canStartPictureInPictureAutomaticallyFromInline = true
        }
        playerVC.entersFullScreenWhenPlaybackBegins = false
        playerVC.exitsFullScreenWhenPlaybackEnds = false
        playerVC.delegate = self
        self.presentingVideoHostController = controller
        self.activePipPlayerController = playerVC

        func loadCandidate(at idx: Int) {
          guard idx < candidates.count else {
            self.activeItemStatusObservation = nil
            if let webUrl = URL(string: fallbackStr) {
              playerVC.dismiss(animated: false) {
                let safariVC = SFSafariViewController(url: webUrl)
                controller.present(safariVC, animated: true)
              }
            }
            return
          }
          let item = makePlayerItem(for: candidates[idx])
          self.activeItemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard self != nil else { return }
            if observed.status == .failed {
              DispatchQueue.main.async {
                loadCandidate(at: idx + 1)
              }
            }
          }
          player.replaceCurrentItem(with: item)
          player.play()
        }

        controller.present(playerVC, animated: true) {
          loadCandidate(at: 0)
        }
      } else if let webUrl = URL(string: fallbackStr) {
        let safariVC = SFSafariViewController(url: webUrl)
        controller.present(safariVC, animated: true)
      }
    }
    return true
  }

  func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
    activePipPlayerController = playerViewController
  }

  func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
    if activePipPlayerController === playerViewController && playerViewController.presentingViewController == nil {
      activePipPlayerController = nil
    }
  }

  func playerViewController(
    _ playerViewController: AVPlayerViewController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    if playerViewController.presentingViewController != nil {
      completionHandler(true)
      return
    }
    if let host = presentingVideoHostController {
      host.present(playerViewController, animated: true) {
        completionHandler(true)
      }
    } else {
      completionHandler(false)
    }
  }

  private func getOrCreateVaultKey() -> String? {
    let service = "top.celechron.aelechron.vault"
    let account = "hive_vault_key_v1"
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data, data.count == 32 {
      return data.base64EncodedString()
    }

    var keyBytes = [UInt8](repeating: 0, count: 32)
    let rndStatus = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
    guard rndStatus == errSecSuccess else {
      return nil
    }
    let keyData = Data(keyBytes)

    let deleteQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account
    ]
    SecItemDelete(deleteQuery as CFDictionary)

    let addQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecValueData as String: keyData,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    ]
    let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
    if addStatus == errSecSuccess {
      return keyData.base64EncodedString()
    }
    return nil
  }

  private func pruneStaleDirectorySlots(baseDir: URL, maxAgeSeconds: TimeInterval = 24 * 60 * 60) {
    let fm = FileManager.default
    let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
    guard let entries = try? fm.contentsOfDirectory(
      at: baseDir,
      includingPropertiesForKeys: [.contentModificationDateKey],
      options: []
    ) else {
      return
    }
    for entry in entries {
      if let attrs = try? entry.resourceValues(forKeys: [.contentModificationDateKey]),
         let modified = attrs.contentModificationDate,
         modified < cutoff {
        try? fm.removeItem(at: entry)
      }
    }
  }

  func handleIncomingFileUrls(_ urls: [URL]) {
    let now = Date().timeIntervalSince1970
    recentSharedUrlTimestamps = recentSharedUrlTimestamps.filter { now - $0.value < 2.5 }

    let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("shared_homework", isDirectory: true)
    try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    pruneStaleDirectorySlots(baseDir: baseDir)

    var addedCount = 0
    for (idx, url) in urls.enumerated() where url.isFileURL {
      let key = url.standardizedFileURL.path
      if let prev = recentSharedUrlTimestamps[key], now - prev < 2.0 {
        continue
      }
      recentSharedUrlTimestamps[key] = now

      let scoped = url.startAccessingSecurityScopedResource()
      defer {
        if scoped {
          url.stopAccessingSecurityScopedResource()
        }
      }

      let rawName = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
      let safeName = rawName.isEmpty ? "shared_attachment_\(idx + 1)" : rawName
      let slotDir = baseDir.appendingPathComponent("\(Int64(now * 1000))_\(idx)", isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: slotDir, withIntermediateDirectories: true)
        let dstUrl = slotDir.appendingPathComponent(safeName)
        if FileManager.default.fileExists(atPath: dstUrl.path) {
          try FileManager.default.removeItem(at: dstUrl)
        }
        try FileManager.default.copyItem(at: url, to: dstUrl)
        let attrs = try FileManager.default.attributesOfItem(atPath: dstUrl.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        if size > 0 {
          pendingSharedFiles.append([
            "name": safeName,
            "size": size,
            "path": dstUrl.path
          ])
          addedCount += 1
        }
        // Clean up Documents/Inbox copy created by iOS when LSSupportsOpeningDocumentsInPlace is false
        if url.path.contains("/Documents/Inbox/") {
          try? FileManager.default.removeItem(at: url)
        }
      } catch {
        continue
      }
    }

    if addedCount > 0 {
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        if self.widgetChannel == nil {
          self.setupWidgetMethodChannel()
        }
        self.widgetChannel?.invokeMethod(
          "onSharedFilesAvailable",
          arguments: ["count": self.pendingSharedFiles.count]
        )
      }
    }
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey : Any] = [:]
  ) -> Bool {
    if url.isFileURL {
      handleIncomingFileUrls([url])
      return true
    }
    if url.scheme == "celechron" {
      let target = url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      if !target.isEmpty {
        pendingRoute = target
        if widgetChannel == nil {
          setupWidgetMethodChannel()
        }
        widgetChannel?.invokeMethod("onWidgetRoute", arguments: ["target": target])
      }
      return true
    }
    return super.application(app, open: url, options: options)
  }
}
