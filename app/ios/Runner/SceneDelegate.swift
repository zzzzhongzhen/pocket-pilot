import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    if let url = connectionOptions.urlContexts.first?.url {
      NativeActionPlugin.dispatchDeepLink(url.absoluteString)
    }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    super.scene(scene, openURLContexts: URLContexts)
    if let url = URLContexts.first?.url {
      NativeActionPlugin.dispatchDeepLink(url.absoluteString)
    }
  }

  override func sceneDidEnterBackground(_ scene: UIScene) {
    super.sceneDidEnterBackground(scene)
    // 禁止 iOS 下次冷启动时闪现上次退后台前的旧页面截图快照，统一从干净启动屏平滑进入首页
    UIApplication.shared.ignoreSnapshotOnNextApplicationLaunch()
  }
}
