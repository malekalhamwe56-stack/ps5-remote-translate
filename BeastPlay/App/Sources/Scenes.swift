// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import MetalKit
import SwiftUI
import UIKit
import WebKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let result = bp_init()
        if result != 0 {
            AppModel.shared.log("تعذر تهيئة المكتبة: \(result)")
        }
        Trail.resume()
        return true
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        Trail.note("memory warning")
    }
}

final class MainSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = ControlViewController(rootView: ContentView(model: AppModel.shared))
        window.makeKeyAndVisible()
        self.window = window
        // Locking the phone would cut the picture on the glasses.
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        Trail.note("app active")
    }

    func sceneWillResignActive(_ scene: UIScene) {
        Trail.note("app inactive")
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        Trail.note("app in background")
        // iOS suspends the app and forbids GPU work here, so end the session cleanly.
        AppModel.shared.screenFeed.stop()
        AppModel.shared.disconnect()
    }
}

/// Hosts the phone controls and asks iOS for the external display.
final class ControlViewController: UIHostingController<ContentView> {
    private var displayRegistration: Any?

    override func viewDidLoad() {
        super.viewDidLoad()
        // iOS 27 connects an external-display scene only after this registration.
        // BP_SDK_BEFORE_27 is set only by the compile check that uses an older Xcode.
        #if !BP_SDK_BEFORE_27
        if #available(iOS 27.0, *) {
            let configuration = UISceneConfiguration()
            configuration.delegateClass = ExternalSceneDelegate.self
            let accessory = UISceneAccessory.externalNonInteractive(sceneConfiguration: configuration)
            displayRegistration = registerSceneAccessory(accessory)
        }
        #endif
    }
}

final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        // The default compensation rescales the picture, which would ruin per-pixel correction.
        windowScene.screen.overscanCompensation = UIScreen.OverscanCompensation.none
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = ExternalViewController()
        window.isHidden = false
        self.window = window
        Trail.note("external display connected")
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        Trail.note("external display disconnected")
        AppModel.shared.glassesScreen?.hideWeb()
        window = nil
        AppModel.shared.displayText = nil
        AppModel.shared.displayHeadroom = nil
    }
}

/// Full-screen picture on the glasses, one drawable pixel per output pixel.
final class ExternalViewController: UIViewController {
    private var metalView: MTKView?
    private var renderer: VideoRenderer?
    private var subtitles: UIViewController?
    private var web: WKWebView?

    /// Shows the in-app browser's page itself on the glasses: nothing is captured, so the
    /// colour-fringe correction does not act on it.
    func show(web page: WKWebView) {
        page.removeFromSuperview()
        page.frame = view.bounds
        page.pageZoom = max(1, view.bounds.width / 960) // text readable on the glasses
        view.addSubview(page)
        web = page
        metalView?.isPaused = true
        metalView?.isHidden = true
    }

    func hideWeb() {
        guard let page = web else { return }
        if page.superview === view { page.removeFromSuperview() }
        page.pageZoom = 1
        web = nil
        metalView?.isHidden = false
        metalView?.isPaused = false
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        AppModel.shared.glassesScreen = self
        guard let core = RenderCore.shared else { return }
        let metalView = MTKView(frame: view.bounds, device: core.device)
        metalView.colorPixelFormat = RenderCore.outputFormat
        metalView.autoResizeDrawable = false
        let renderer = VideoRenderer(core: core, model: AppModel.shared, applyCorrection: true)
        metalView.delegate = renderer
        view.addSubview(metalView)
        self.metalView = metalView
        self.renderer = renderer

        // The translated line sits above the picture.
        let overlay = UIHostingController(rootView: SubtitleOverlay(translator: AppModel.shared.translator))
        overlay.view.backgroundColor = .clear
        addChild(overlay)
        view.addSubview(overlay.view)
        overlay.didMove(toParent: self)
        subtitles = overlay
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        subtitles?.view.frame = view.bounds
        web?.frame = view.bounds
        guard let metalView, let screen = view.window?.windowScene?.screen else { return }
        metalView.frame = view.bounds
        let scale = screen.nativeScale
        metalView.contentScaleFactor = scale
        let size = CGSize(width: (view.bounds.width * scale).rounded(),
                          height: (view.bounds.height * scale).rounded())
        metalView.drawableSize = size
        metalView.preferredFramesPerSecond = screen.maximumFramesPerSecond
        AppModel.shared.displayText = "\(Int(size.width)) × \(Int(size.height))، حتى \(screen.maximumFramesPerSecond) Hz"
        AppModel.shared.displayHeadroom = Double(screen.potentialEDRHeadroom)
    }
}
