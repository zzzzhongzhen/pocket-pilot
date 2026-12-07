import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    super.applicationDidEnterBackground(application)
    application.ignoreSnapshotOnNextApplicationLaunch()
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "LocalLlmPlugin") {
      LocalLlmPlugin.register(with: registrar)
    }
    if let nativeRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "NativeActionPlugin") {
      NativeActionPlugin.register(with: nativeRegistrar)
    }
  }
}
