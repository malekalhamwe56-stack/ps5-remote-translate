// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreImage
import CoreMedia
import ImageIO
import QuartzCore
import ReplayKit
import SwiftUI
import WebKit

/// Experimental. Takes pictures of this app's own screen with ReplayKit's in-app capture (iOS
/// asks the user first), cuts out the browser and hands it to the renderer, which applies the
/// same colour-fringe correction as for the stream. Pictures stay in memory; nothing is saved
/// or sent anywhere, and the web page is not changed. Not tested on a device when written:
/// iOS may refuse the capture while a second screen is in use, or leave protected video out.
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
        status = "ينتظر موافقتك على تسجيل الشاشة"
        rate = 0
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
        let recorder = RPScreenRecorder.shared()
        if running || recorder.isRecording {
            recorder.stopCapture { _ in }
        }
        running = false
        rate = 0
    }

    private func started(_ error: Error?, available: Bool) {
        if let error {
            lock.lock(); wanted = false; lock.unlock()
            running = false
            let code = (error as NSError).code
            status = "iOS لم يسمح بالتقاط الشاشة: \(error.localizedDescription) (رمز \(code)، متاح: \(available ? "نعم" : "لا"))"
            Trail.note("browser capture failed, code \(code)")
            return
        }
        lock.lock(); let still = wanted; lock.unlock()
        guard still else {
            RPScreenRecorder.shared().stopCapture { _ in }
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

/// Keeps one web view alive while the browser is open.
@MainActor
final class WebHolder: ObservableObject {
    let view: WKWebView

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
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

    /// Removes cookies, sign-ins and caches this browser has stored.
    func forgetEverything() {
        WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in self?.open("https://m.youtube.com") }
        }
    }
}

private struct BrowserWebView: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// The phone shows a 16:9 browser in the middle of its screen; the glasses show that box,
/// corrected. Buttons stay outside the box so they do not appear on the glasses.
struct GlassesBrowser: View {
    @ObservedObject var model: AppModel
    @ObservedObject var feed: ScreenFeed
    let close: () -> Void
    @StateObject private var web = WebHolder()
    @State private var typing = false
    @State private var address = ""

    var body: some View {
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
                        VStack(spacing: 12) { closeButton; addressButton; Spacer(); backButton; reloadButton }
                        Spacer()
                        VStack(spacing: 12) { sendButton; readout; Spacer(); turnButton; eraseButton }
                    }
                    .padding(12)
                } else {
                    VStack {
                        HStack(spacing: 12) { closeButton; addressButton; backButton; reloadButton }
                        Text("اقلب التلفون بالعرض").font(.footnote).foregroundStyle(.white)
                        Spacer()
                        readout
                        HStack(spacing: 12) { sendButton; turnButton; eraseButton }
                    }
                    .padding(.vertical, 60)
                }
            }
            .onAppear { feed.setCrop(area) }
            .onChange(of: area) { _, new in feed.setCrop(new) }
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
            feed.stop()
            model.frames.clear()
        }
        .alert("العنوان أو كلمات البحث", isPresented: $typing) {
            TextField("youtube.com", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("افتح") { web.open(address) }
            Button("إلغاء", role: .cancel) {}
        }
    }

    /// Shown over the box only while nothing is being captured, so it never reaches the glasses.
    @ViewBuilder private var notice: some View {
        if !feed.running {
            Text(model.displayText == nil
                 ? "وصّل النظارة، ثم اضغط الزر الأخضر لترسل المتصفح إليها"
                 : "اضغط الزر الأخضر لترسل المتصفح إلى النظارة. \(feed.status)")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(8)
                .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                .padding(8)
                .environment(\.layoutDirection, .rightToLeft)
        }
    }

    private func icon(_ name: String, _ label: String, tint: Color = .white,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).frame(width: 30, height: 30)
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
    private var turnButton: some View { icon("rotate.right", "لف الصورة على النظارة") { feed.turns += 1 } }
    private var eraseButton: some View { icon("trash", "امسح بيانات المتصفح") { web.forgetEverything() } }
    private var sendButton: some View {
        icon(feed.running ? "stop.fill" : "eyeglasses", feed.running ? "أوقف الإرسال" : "أرسل إلى النظارة",
             tint: feed.running ? .red : .green) {
            if feed.running { feed.stop() } else { feed.start() }
        }
    }
}
