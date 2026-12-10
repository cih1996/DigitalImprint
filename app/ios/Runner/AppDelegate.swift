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

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // 嵌在应用里的 AgentKernel（app/native/di_ak）。一次调用是一轮对话，会等模型回完，所以放到后台线程。
    let kernel = FlutterMethodChannel(
      name: "digital_imprint/kernel",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    kernel.setMethodCallHandler { call, result in
      guard call.method == "call", let req = call.arguments as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        var out = "{\"ok\":false,\"error\":\"内核没有返回\"}"
        if let p = di_ak_call(req) {
          out = String(cString: p)
          di_ak_free(p)
        }
        DispatchQueue.main.async { result(out) }
      }
    }
  }
}
