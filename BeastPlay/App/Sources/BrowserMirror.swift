// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreImage
import CoreMedia
import ImageIO
import QuartzCore
import ReplayKit
#if !BP_SDK_BEFORE_27
import ScreenCaptureKit
#endif
import SwiftUI
import WebKit

/// Experimental. Takes pictures of this app's own screen (ScreenCaptureKit on iOS 27, ReplayKit
/// before; iOS asks the user first), cuts out the browser and hands it to the renderer, which
/// applies the same colour-fringe correction as for the stream. Pictures stay in memory;
/// nothing is saved or sent anywhere. ReplayKit gave no picture on the glasses on the user's
/// phone; the ScreenCaptureKit path is not tested on a device. Either may be refused while a
/// second screen is in use, and protected video is left out.
final class ScreenFeed: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status = "لم يُجرَّب بعد"
    /// Pictures that arrived in the last full second.
    @Published private(set) var rate = 0
    /// Quarter turns added by the user in case the captured picture arrives sideways.
    var turns: Int {
        get { lock.lock(); defer { lock.unlock() }; return quarterTurns }
        set { lock.lock(); quarterTurns = newValue % 4; lock.unlock() }
    }
    var output: ((CVPixelBuffer) -> Void)?

    private let lock = NSLock() // guards the three values the capture thread reads
    private var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var wanted = false
    private var quarterTurns = 0
    private var share: AnyObject? // ShareCapture, main thread only

    // Capture thread only.
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var count = 0
    private var windowStart: CFTimeInterval = 0

    /// The part of the screen to show: 0...1, origin at the top left.
    func setCrop(_ rect: CGRect) {
        lock.lock(); crop = rect; lock.unlock()
    }

    func start() {
        lock.lock(); wanted = true; lock.unlock()
        rate = 0
        #if !BP_SDK_BEFORE_27
        if #available(iOS 27.0, *) {
            startSharing()
            return
        }
        #endif
        status = "ينتظر موافقتك على تسجيل الشاشة"
        let recorder = RPScreenRecorder.shared()
        let available = recorder.isAvailable
        Trail.note("browser capture requested, available \(available)")
        recorder.isMicrophoneEnabled = false
        recorder.startCapture(handler: { [weak self] sample, type, error in
            guard error == nil, type == .video else { return }
            self?.take(sample)
        }, completionHandler: { [weak self] error in
            DispatchQueue.main.async { self?.started(error, available: available) }
        })
    }

    func stop() {
        lock.lock(); let was = wanted; wanted = false; lock.unlock()
        guard was else { return }
        halt()
        running = false
        rate = 0
    }

    #if !BP_SDK_BEFORE_27
    @available(iOS 27.0, *)
    private func startSharing() {
        status = "وافق في نافذة النظام على التقاط التطبيق"
        let available = SCContentSharingPicker.shared.isAvailable
        Trail.note("screen sharing picker requested, available \(available)")
        let capture = ShareCapture(
            sample: { [weak self] sample in self?.take(sample) },
            began: { [weak self] error in self?.started(error, available: available) },
            ended: { [weak self] error in self?.ended(error) })
        share = capture
        capture.present()
    }
    #endif

    private func halt() {
        #if !BP_SDK_BEFORE_27
        if #available(iOS 27.0, *), let capture = share as? ShareCapture {
            capture.stop()
            share = nil
            return
        }
        #endif
        let recorder = RPScreenRecorder.shared()
        if running || recorder.isRecording {
            recorder.stopCapture { _ in }
        }
    }

    /// The system stopped a capture that was running.
    private func ended(_ error: Error) {
        stop()
        status = "أوقف iOS الالتقاط: \(error.localizedDescription) (رمز \((error as NSError).code))"
        Trail.note("browser capture stopped by the system, code \((error as NSError).code)")
    }

    private func started(_ error: Error?, available: Bool) {
        if let error {
            lock.lock(); wanted = false; lock.unlock()
            halt()
            running = false
            let code = (error as NSError).code
            status = "iOS لم يسمح بالتقاط الشاشة: \(error.localizedDescription) (رمز \(code)، متاح: \(available ? "نعم" : "لا"))"
            Trail.note("browser capture failed, code \(code)")
            return
        }
        lock.lock(); let still = wanted; lock.unlock()
        guard still else {
            halt()
            return
        }
        running = true
        status = "بدأ الالتقاط، لم تصل صورة بعد"
        Trail.note("browser capture started")
    }

    private func take(_ sample: CMSampleBuffer) {
        lock.lock()
        let area = crop
        let on = wanted
        let extra = quarterTurns
        lock.unlock()
        guard on, let input = CMSampleBufferGetImageBuffer(sample) else { return }

        var image = CIImage(cvPixelBuffer: input)
        var reported: UInt32 = 0
        if let value = CMGetAttachment(sample, key: RPVideoSampleOrientationKey as CFString,
                                       attachmentModeOut: nil) as? NSNumber,
           let orientation = CGImagePropertyOrientation(rawValue: value.uint32Value) {
            image = image.oriented(orientation)
            reported = value.uint32Value
        }
        switch extra {
        case 1: image = image.oriented(.right)
        case 2: image = image.oriented(.down)
        case 3: image = image.oriented(.left)
        default: break
        }

        let whole = image.extent
        // Core Image counts from the bottom left.
        let part = CGRect(x: whole.minX + area.minX * whole.width,
                          y: whole.minY + (1 - area.maxY) * whole.height,
                          width: area.width * whole.width,
                          height: area.height * whole.height).integral
        guard part.width > 16, part.height > 16 else { return }
        let scale = min(1920 / part.width, 1080 / part.height)
        let size = CGSize(width: (part.width * scale).rounded(), height: (part.height * scale).rounded())
        image = image.cropped(to: part)
            .transformed(by: CGAffineTransform(translationX: -part.minX, y: -part.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        guard let buffer = makeBuffer(size) else { return }
        context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: size),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        output?(buffer)
        report(input, orientation: reported)
    }

    private func makeBuffer(_ size: CGSize) -> CVPixelBuffer? {
        if size != poolSize || pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &made)
            pool = made
            poolSize = size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }

    /// Once a second, what arrived: enough to see from a screenshot what went wrong.
    private func report(_ input: CVPixelBuffer, orientation: UInt32) {
        count += 1
        let now = CACurrentMediaTime()
        guard now - windowStart >= 1 else { return }
        let pictures = count
        let text = "يعمل: \(CVPixelBufferGetWidth(input))×\(CVPixelBufferGetHeight(input))، اتجاه \(orientation)، \(pictures) صورة بالثانية"
        count = 0
        windowStart = now
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running else { return }
            if self.rate == 0 { Trail.note("browser capture delivering pictures") }
            self.rate = pictures
            self.status = text
        }
    }
}

#if !BP_SDK_BEFORE_27
/// ScreenCaptureKit (iOS 27): the system picker, limited to this app's own content.
@available(iOS 27.0, *)
private final class ShareCapture: NSObject, SCContentSharingPickerObserver, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "beastplay.sharing", qos: .userInteractive)
    private let sample: (CMSampleBuffer) -> Void
    private let began: (Error?) -> Void
    private let ended: (Error) -> Void
    private var running: SCStream? // main thread only
    private var stopped = false   // main thread only

    init(sample: @escaping (CMSampleBuffer) -> Void, began: @escaping (Error?) -> Void,
         ended: @escaping (Error) -> Void) {
        self.sample = sample
        self.began = began
        self.ended = ended
        super.init()
    }

    func present() {
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.showsMicrophoneControl = false
        configuration.showsCameraControl = false
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        picker.presentForCurrentApplication()
    }

    func stop() {
        stopped = true
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        running?.stopCapture { _ in }
        running = nil
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                              for stream: SCStream?) {
        DispatchQueue.main.async { self.begin(filter) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        let cancelled = NSError(domain: "BeastPlay", code: 0,
                                userInfo: [NSLocalizedDescriptionKey: "أُلغيت نافذة الالتقاط"])
        DispatchQueue.main.async { if !self.stopped { self.began(cancelled) } }
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        DispatchQueue.main.async { if !self.stopped { self.began(error) } }
    }

    private func begin(_ filter: SCContentFilter) {
        guard !stopped, running == nil else { return }
        let new = SCStream(filter: filter, configuration: SCStreamConfiguration(), delegate: self)
        do {
            try new.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            began(error)
            return
        }
        running = new
        new.startCapture { error in
            DispatchQueue.main.async { if !self.stopped { self.began(error) } }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .screen { sample(sampleBuffer) }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        DispatchQueue.main.async { if !self.stopped { self.ended(error) } }
    }
}
#endif

/// Keeps one web view alive while the browser is open.
@MainActor
final class WebHolder: ObservableObject {
    let view: WKWebView

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = [] // so the remote can press play
        view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsBackForwardNavigationGestures = true
        open("https://m.youtube.com")
    }

    func open(_ typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var address = text
        if !text.contains("://") {
            if text.contains(".") && !text.contains(" ") {
                address = "https://" + text
            } else {
                var search = URLComponents(string: "https://www.google.com/search")
                search?.queryItems = [URLQueryItem(name: "q", value: text)]
                address = search?.url?.absoluteString ?? ""
            }
        }
        if let url = URL(string: address) { view.load(URLRequest(url: url)) }
    }

    private func run(_ script: String) {
        view.evaluateJavaScript(script, completionHandler: nil)
    }

    func playPause() {
        run("(() => { const v = document.querySelector('video'); if (v) { v.paused ? v.play() : v.pause() } })()")
    }

    func seek(_ seconds: Int) {
        run("(() => { const v = document.querySelector('video'); if (v) { v.currentTime += \(seconds) } })()")
    }

    func scroll(_ screens: Double) {
        run("window.scrollBy(0, window.innerHeight * \(screens))")
    }

    /// Hides everything but the page's first video and stretches it over the view; a second
    /// call undoes it. Only the look of the page on this phone changes.
    func toggleFill() {
        run("""
        (() => {
          const old = document.getElementById('bp-fill');
          if (old) {
            old.remove();
            document.querySelectorAll('[data-bp]').forEach(e => e.removeAttribute('data-bp'));
            return;
          }
          const v = document.querySelector('video');
          if (!v) return;
          for (let e = v.parentElement; e && e !== document.body; e = e.parentElement) e.setAttribute('data-bp', 'up');
          v.setAttribute('data-bp', 'video');
          const s = document.createElement('style');
          s.id = 'bp-fill';
          s.textContent = 'html,body{overflow:hidden!important;background:#000!important}'
            + 'body *{visibility:hidden!important}'
            + 'body [data-bp=up]{transform:none!important;filter:none!important;perspective:none!important;contain:none!important;will-change:auto!important;overflow:visible!important}'
            + 'body [data-bp=video]{visibility:visible!important;position:fixed!important;left:0!important;top:0!important;width:100vw!important;height:100vh!important;max-width:none!important;max-height:none!important;margin:0!important;transform:none!important;object-fit:contain!important;background:#000!important;z-index:2147483647!important}';
          document.head.appendChild(s);
        })()
        """)
    }

    func zoom(_ factor: Double) {
        view.pageZoom = min(4, max(1, view.pageZoom * CGFloat(factor)))
    }

    /// What the page and its video are doing, to see why nothing shows. No address, no content.
    func report(_ done: @escaping (String) -> Void) {
        let inWindow = view.window != nil
        let size = view.bounds.size
        view.evaluateJavaScript("""
        (() => {
          const v = document.querySelector('video');
          return 'page ' + document.visibilityState + ' ' + innerWidth + 'x' + innerHeight
            + (v ? ', video ' + v.videoWidth + 'x' + v.videoHeight + ' ready ' + v.readyState
              + (v.paused ? ' paused' : ' playing') + ' at ' + Math.round(v.currentTime) : ', no video');
        })()
        """) { value, _ in
            done("window \(inWindow ? "yes" : "no"), view \(Int(size.width))x\(Int(size.height)), \(value as? String ?? "script failed")")
        }
    }

    /// Removes cookies, sign-ins and caches this browser has stored.
    func forgetEverything() {
        WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in self?.open("https://m.youtube.com") }
        }
    }
}

/// Gives whatever it holds its own size.
private final class FillBox: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        subviews.forEach { $0.frame = bounds }
    }
}

/// The web view moves between the phone and the glasses, so SwiftUI only gets a box for it.
private struct BrowserWebView: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> FillBox { FillBox() }

    func updateUIView(_ box: FillBox, context: Context) {
        guard view.superview !== box else { return }
        view.removeFromSuperview()
        box.addSubview(view)
        box.setNeedsLayout()
    }
}

/// Two ways to the glasses. Direct: the page itself moves to the glasses screen and the phone
/// becomes its remote; nothing is captured, so there is no colour-fringe correction.
/// Corrected (experimental): the phone shows a 16:9 browser in the middle of its screen and
/// the glasses show a captured, corrected copy of that box.
struct GlassesBrowser: View {
    @ObservedObject var model: AppModel
    @ObservedObject var feed: ScreenFeed
    let close: () -> Void
    @StateObject private var web = WebHolder()
    @State private var typing = false
    @State private var address = ""
    @State private var direct = false
    @State private var state = "" // what the page on the glasses reports

    var body: some View {
        ZStack { // one view, so appear and disappear do not fire on switching
            if direct { remote } else { phoneBrowser }
        }
        .ignoresSafeArea()
        .environment(\.layoutDirection, .leftToRight)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            model.disconnect() // one source of pictures at a time
            model.translator.reset()
            model.frames.clear()
        }
        .onDisappear {
            model.glassesScreen?.hideWeb()
            feed.stop()
            model.frames.clear()
        }
        .onChange(of: model.displayText) { _, text in
            if text == nil && direct { backToPhone() } // glasses unplugged
        }
        .alert("العنوان أو كلمات البحث", isPresented: $typing) {
            TextField("youtube.com", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("افتح") { web.open(address) }
            Button("إلغاء", role: .cancel) {}
        }
    }

    private var phoneBrowser: some View {
        GeometryReader { screen in
            let full = screen.size
            let height = min(full.height, full.width * 9 / 16)
            let width = height * 16 / 9
            let area = CGRect(x: (1 - width / full.width) / 2, y: (1 - height / full.height) / 2,
                              width: width / full.width, height: height / full.height)
            ZStack {
                Color.black
                BrowserWebView(view: web.view)
                    .frame(width: width, height: height)
                    .overlay(alignment: .bottom) { notice }
                if full.width > full.height {
                    HStack {
                        VStack(spacing: 10) { closeButton; addressButton; Spacer(); backButton; reloadButton }
                        Spacer()
                        VStack(spacing: 10) { directButton; correctedButton; readout; Spacer(); turnButton; eraseButton }
                    }
                    .padding(12)
                } else {
                    VStack {
                        HStack(spacing: 12) { closeButton; addressButton; backButton; reloadButton }
                        Spacer()
                        readout
                        HStack(spacing: 16) { directButton; correctedButton; turnButton; eraseButton }
                    }
                    .padding(.vertical, 60)
                }
            }
            .onAppear { feed.setCrop(area) }
            .onChange(of: area) { _, new in feed.setCrop(new) }
        }
    }

    /// The phone while the page is on the glasses.
    private var remote: some View {
        ZStack {
            Color.black
            ScrollView {
                VStack(spacing: 16) {
                    Text("الصفحة الآن على النظارة، دون تصحيح الانحراف. للضغط على شي أو للكتابة رجّعها للتلفون.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .environment(\.layoutDirection, .rightToLeft)
                    HStack(spacing: 24) {
                        icon("gobackward.10", "رجوع 10 ثوان") { web.seek(-10) }
                        icon("playpause.fill", "تشغيل أو إيقاف", caption: "تشغيل", tint: .green) { web.playPause() }
                        icon("goforward.10", "تقديم 10 ثوان") { web.seek(10) }
                    }
                    Button("املأ النظارة بالفيديو (أو ارجع للصفحة)") { web.toggleFill() }
                        .buttonStyle(.bordered)
                    HStack(spacing: 24) {
                        icon("arrow.up", "اصعد بالصفحة", caption: "صعود") { web.scroll(-0.6) }
                        icon("arrow.down", "انزل بالصفحة", caption: "نزول") { web.scroll(0.6) }
                        icon("minus.magnifyingglass", "صغّر", caption: "صغّر") { web.zoom(0.8) }
                        icon("plus.magnifyingglass", "كبّر", caption: "كبّر") { web.zoom(1.25) }
                    }
                    Button("رجّعها للتلفون") { backToPhone() }
                        .buttonStyle(.borderedProminent)
                    Text(state)
                        .font(.caption2)
                        .foregroundStyle(.gray)
                    Button("أغلق المتصفح") { close() }
                        .buttonStyle(.bordered)
                }
                .foregroundStyle(.white)
                .padding(.vertical, 60)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func toGlasses() {
        guard let screen = model.glassesScreen, model.displayText != nil else {
            Trail.note("browser: no glasses screen, display \(model.displayText == nil ? "none" : "reported")")
            return
        }
        feed.stop()
        screen.show(web: web.view)
        direct = true
        state = ""
        Trail.note("browser moved to the glasses")
        checkPage()
    }

    /// A little later, and again after the user has had time to press play.
    private func checkPage() {
        Task { @MainActor in
            for seconds in [3, 9] {
                try? await Task.sleep(for: .seconds(seconds))
                guard direct else { return }
                web.report { text in
                    state = text
                    Trail.note("browser on glasses: \(text)")
                }
            }
        }
    }

    private func backToPhone() {
        model.glassesScreen?.hideWeb()
        direct = false
        Trail.note("browser back on the phone")
    }

    /// Shown over the box only while nothing is being captured, so it never reaches the glasses.
    @ViewBuilder private var notice: some View {
        if !feed.running {
            Text(model.displayText == nil
                 ? "وصّل النظارة أولاً"
                 : "«مباشر» ينقل الصفحة للنظارة. «تصحيح» تجريبي: \(feed.status)")
                .font(.caption2)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(6)
                .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                .padding(6)
                .environment(\.layoutDirection, .rightToLeft)
                .allowsHitTesting(false)
        }
    }

    private func icon(_ name: String, _ label: String, caption: String? = nil, tint: Color = .white,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: name).frame(width: 30, height: 30)
                if let caption { Text(caption).font(.caption2) }
            }
        }
        .buttonStyle(.bordered)
        .tint(tint)
        .accessibilityLabel(label)
    }

    /// Outside the box, for a screenshot when nothing reaches the glasses: whether iOS has
    /// given the app the glasses screen, and how many captured pictures arrive a second.
    private var readout: some View {
        VStack(spacing: 2) {
            Text(model.displayText == nil ? "نظارة ✗" : "نظارة ✓")
            Text(feed.running ? "لقط \(feed.rate)/ث" : "لقط ✗")
        }
        .font(.caption2)
        .foregroundStyle(.white)
    }

    private var closeButton: some View { icon("xmark", "إغلاق") { close() } }
    private var addressButton: some View { icon("magnifyingglass", "العنوان") { typing = true } }
    private var backButton: some View { icon("chevron.backward", "رجوع") { _ = web.view.goBack() } }
    private var reloadButton: some View { icon("arrow.clockwise", "إعادة تحميل") { _ = web.view.reload() } }
    private var turnButton: some View { icon("rotate.right", "لف الصورة الملتقطة") { feed.turns += 1 } }
    private var eraseButton: some View { icon("trash", "امسح بيانات المتصفح") { web.forgetEverything() } }
    private var directButton: some View {
        icon("tv", "اعرض الصفحة على النظارة مباشرة", caption: "مباشر",
             tint: model.displayText == nil ? .gray : .green) { toGlasses() }
    }
    private var correctedButton: some View {
        icon(feed.running ? "stop.fill" : "eyeglasses",
             feed.running ? "أوقف الالتقاط" : "أرسل مع تصحيح الانحراف",
             caption: feed.running ? "أوقف" : "تصحيح",
             tint: feed.running ? .red : .blue) {
            if feed.running { feed.stop() } else { feed.start() }
        }
    }
}
