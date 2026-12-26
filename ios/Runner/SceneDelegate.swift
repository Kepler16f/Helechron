import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    let fileUrls = connectionOptions.urlContexts.map(\.url).filter(\.isFileURL)
    if !fileUrls.isEmpty {
      (UIApplication.shared.delegate as? AppDelegate)?.handleIncomingFileUrls(fileUrls)
    }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    let fileUrls = URLContexts.map(\.url).filter(\.isFileURL)
    if !fileUrls.isEmpty {
      (UIApplication.shared.delegate as? AppDelegate)?.handleIncomingFileUrls(fileUrls)
    }
    let remaining = URLContexts.filter { !$0.url.isFileURL }
    if !remaining.isEmpty {
      super.scene(scene, openURLContexts: remaining)
    }
  }
}
