import UIKit

/// 不使用 UIScene 生命周期：一个窗口一个 VC，最省事也最不容易在后台被挂起时丢状态。
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.backgroundColor = .black
        window.rootViewController = WebHostViewController()
        self.window = window
        window.makeKeyAndVisible()
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .allButUpsideDown
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        // WASM 运行时吃 1GB+ 内存，收到警告说明 WebContent 进程已经接近 jetsam 上限
        print("[aya] memory warning")
    }
}
