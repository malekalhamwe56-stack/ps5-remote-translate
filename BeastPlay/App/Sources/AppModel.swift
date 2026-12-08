// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import Combine
import Foundation
import Security

struct PairedConsole: Codable, Equatable {
    var nickname: String
    var registKey: Data
    var rpKey: Data
}

/// Keychain items, readable on this device only.
enum SecureStore {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "BeastPlay", kSecAttrAccount: account]
    }

    static func load(_ account: String) -> Data? {
        var request = query(account)
        request[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// Passing nil deletes the item.
    @discardableResult
    static func save(_ data: Data?, as account: String) -> Bool {
        SecItemDelete(query(account) as CFDictionary)
        guard let data else { return true }
        var item = query(account)
        item[kSecValueData] = data
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

/// Pairing keys.
enum ConsoleStore {
    static func load() -> PairedConsole? {
        SecureStore.load("console").flatMap { try? JSONDecoder().decode(PairedConsole.self, from: $0) }
    }

    @discardableResult
    static func save(_ console: PairedConsole?) -> Bool {
        guard let console else { return SecureStore.save(nil, as: "console") }
        guard let data = try? JSONEncoder().encode(console) else { return false }
        return SecureStore.save(data, as: "console")
    }
}

/// Offsets in external-display pixels.
struct CorrectionSettings: Codable, Equatable {
    var redX: Float = 0
    var redY: Float = 0
    var blueX: Float = 0
    var blueY: Float = 0
    var redRadial: Float = 0
    var blueRadial: Float = 0
}

/// Extra correction at one side of the picture, in pixels.
struct SideShift: Codable, Equatable {
    var redX: Float = 0
    var redY: Float = 0
    var blueX: Float = 0
    var blueY: Float = 0

    var red: SIMD2<Float> { SIMD2(redX, redY) }
    var blue: SIMD2<Float> { SIMD2(blueX, blueY) }
}

/// One `SideShift` per side. Kept apart from `CorrectionSettings` so that values saved by
/// earlier builds still load.
struct SideCorrection: Codable, Equatable {
    var top = SideShift()
    var bottom = SideShift()
    var left = SideShift()
    var right = SideShift()
}

/// What one earlier build saved: vertical amounts for the top and bottom only.
private struct VerticalCorrection: Codable {
    var redTop: Float
    var redBottom: Float
    var blueTop: Float
    var blueBottom: Float
}

/// Picture adjustments. The defaults leave the picture unchanged.
struct ColorSettings: Codable, Equatable {
    var exposure: Float = 0
    var contrast: Float = 1
    var saturation: Float = 1
    var vibrance: Float = 0
    var temperature: Float = 0
    var tint: Float = 0
    var shadows: Float = 0
    var highlights: Float = 0
    var gamma: Float = 1
    var black: Float = 0
    var gainR: Float = 1
    var gainG: Float = 1
    var gainB: Float = 1
    var hue: Float = 0
    var sharpness: Float = 0

    static let presets: [ColorPreset] = [
        ColorPreset(name: "الأصلي", value: ColorSettings()),
        ColorPreset(name: "حيوي", value: ColorSettings(contrast: 1.08, saturation: 1.15, vibrance: 0.25, sharpness: 0.3)),
        ColorPreset(name: "سينمائي", value: ColorSettings(contrast: 1.1, saturation: 0.92, temperature: 0.15, shadows: -0.1, black: 0.01)),
        ColorPreset(name: "رؤية بالظلام", value: ColorSettings(shadows: 0.6, gamma: 1.15, sharpness: 0.2)),
        ColorPreset(name: "دافئ", value: ColorSettings(exposure: -0.1, temperature: 0.35)),
    ]
}

struct ColorPreset: Identifiable {
    let name: String
    let value: ColorSettings
    var id: String { name }
}

enum LinkState: Equatable {
    case idle, connecting, streaming
}

/// App state. Main thread only.
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var host = UserDefaults.standard.string(forKey: "host") ?? "" {
        didSet { UserDefaults.standard.set(host, forKey: "host") }
    }
    @Published var accountID = SecureStore.load("account-id").map { String(decoding: $0, as: UTF8.self) } ?? "" {
        didSet { rememberAccountID() }
    }
    @Published var pairingPin = ""
    @Published var loginPin = ""
    @Published private(set) var console = ConsoleStore.load()
    @Published var height = UserDefaults.standard.object(forKey: "height") as? Int ?? 1080 {
        didSet { UserDefaults.standard.set(height, forKey: "height") }
    }
    @Published var fps = UserDefaults.standard.object(forKey: "fps") as? Int ?? 60 {
        didSet { UserDefaults.standard.set(fps, forKey: "fps") }
    }
    @Published var hevc = true
    /// Experimental, never saved, applied when connecting.
    @Published var hdr = false
    /// kbps; 0 asks for the engine's default for the resolution.
    @Published var bitrate = UserDefaults.standard.object(forKey: "bitrateKbps") as? Int ?? 30000 {
        didSet { UserDefaults.standard.set(bitrate, forKey: "bitrateKbps") }
    }
    @Published private(set) var link = LinkState.idle
    @Published private(set) var pairing = false
    @Published var needsLoginPin = false
    @Published var message = "" {
        didSet { Trail.note("message: \(message)") }
    }
    @Published var displayText: String?
    /// How far above SDR white the external screen can go, as iOS reports it. 1 means SDR only.
    @Published var displayHeadroom: Double?
    @Published var gamepadName: String?
    @Published var showOriginal = false
    @Published var correction = AppModel.loadCorrection() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(correction), forKey: "correction") }
    }
    @Published var sides = AppModel.loadSides() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(sides), forKey: "correctionSides") }
    }
    @Published var color = AppModel.loadColor() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(color), forKey: "color") }
    }
    @Published var showPattern = false
    /// Local contrast, 0 off. Saved apart from `color` so saved colour settings still load.
    @Published var clarity = UserDefaults.standard.float(forKey: "clarity") {
        didSet { UserDefaults.standard.set(clarity, forKey: "clarity") }
    }
    /// Left half untouched, right half with the settings. Never saved.
    @Published var splitCompare = false
    /// Against a blue glow around the glasses picture. Saved apart from `correction`,
    /// so values already tuned there are not lost. All are fractions.
    @Published var edgeBlue = UserDefaults.standard.object(forKey: "edgeBlue") as? Double ?? 0 {
        didSet { UserDefaults.standard.set(edgeBlue, forKey: "edgeBlue") }
    }
    @Published var edgeWidth = UserDefaults.standard.object(forKey: "edgeWidth") as? Double ?? 0.08 {
        didSet { UserDefaults.standard.set(edgeWidth, forKey: "edgeWidth") }
    }
    /// `edgeBlue` and `edgeWidth` act along the top and bottom, these two along the left and
    /// right. They start as copies of the first two.
    @Published var edgeBlueSides = UserDefaults.standard.object(forKey: "edgeBlueSides") as? Double
        ?? UserDefaults.standard.object(forKey: "edgeBlue") as? Double ?? 0 {
        didSet { UserDefaults.standard.set(edgeBlueSides, forKey: "edgeBlueSides") }
    }
    @Published var edgeWidthSides = UserDefaults.standard.object(forKey: "edgeWidthSides") as? Double
        ?? UserDefaults.standard.object(forKey: "edgeWidth") as? Double ?? 0.08 {
        didSet { UserDefaults.standard.set(edgeWidthSides, forKey: "edgeWidthSides") }
    }
    @Published var pictureShrink = UserDefaults.standard.object(forKey: "pictureShrink") as? Double ?? 0 {
        didSet { UserDefaults.standard.set(pictureShrink, forKey: "pictureShrink") }
    }
    /// Experimental and never saved: every launch starts with it off.
    @Published var generatedFrames = 0 {
        didSet {
            interpolator.setGeneratedFrames(generatedFrames)
            Trail.note("generated frames between two: \(generatedFrames)")
        }
    }
    /// Experimental, never saved: Apple's super resolution model on decoded frames.
    @Published var aiUpscale = false {
        didSet {
            upscaler.setEnabled(aiUpscale)
            Trail.note("AI upscaling \(aiUpscale ? "on" : "off")")
        }
    }
    /// Experimental, never saved: SDR pictures shown as HDR on screens that can. A conversion
    /// made here, not HDR from the game.
    @Published var expandHDR = false {
        didSet { Trail.note("SDR to HDR \(expandHDR ? "on" : "off")") }
    }
    /// How many times SDR white the brightest parts reach.
    @Published var expandPeak = 2.5
    /// Experimental, never saved: enlarge before shrinking to the screen.
    @Published var supersample = 0 { // 0 off, 4 or 8 for 4K or 8K processing
        didSet {
            supersampleText = ""
            Trail.note("processing before display: \(supersample == 0 ? "off" : "\(supersample)K")")
        }
    }
    /// Written by the renderer; not published, the screen reads it once a second.
    var supersampleText = ""
    /// What the picture is and how it is shown, written by the renderer.
    var pictureText = "" {
        didSet {
            if pictureText != oldValue && !pictureText.isEmpty { Trail.note("picture: \(pictureText)") }
        }
    }
    @Published private(set) var logLines: [String] = []

    let frames = FrameStore()
    let interpolator = BPInterpolator()
    let upscaler = BPUpscaler()
    let translator = SubtitleTranslator()
    let screenFeed = ScreenFeed()
    /// The controller drawing on the glasses, while they are connected.
    weak var glassesScreen: ExternalViewController?
    private let stream = StreamController()
    private var gamepad: GamepadManager?

    private init() {
        upscaler.next = interpolator
        interpolator.output = { [frames] pictures, rate, slots in
            frames.add(pictures.map { $0 as! CVPixelBuffer }, rate: rate, slots: slots)
        }
        screenFeed.output = { [frames] picture in frames.add([picture], rate: 0, slots: 1) }
        // Save the copies now, so a later change of top and bottom does not move the sides.
        if UserDefaults.standard.object(forKey: "edgeBlueSides") == nil {
            UserDefaults.standard.set(edgeBlueSides, forKey: "edgeBlueSides")
        }
        if UserDefaults.standard.object(forKey: "edgeWidthSides") == nil {
            UserDefaults.standard.set(edgeWidthSides, forKey: "edgeWidthSides")
        }
        StreamController.onEvent = { [weak self] event in self?.handle(event) }
        let gamepad = GamepadManager(
            onState: { [weak self] state in self?.stream.send(state) },
            onName: { [weak self] name in self?.gamepadName = name })
        self.gamepad = gamepad
        DispatchQueue.main.async { gamepad.start() }
    }

    private static func loadCorrection() -> CorrectionSettings {
        guard let data = UserDefaults.standard.data(forKey: "correction"),
              let value = try? JSONDecoder().decode(CorrectionSettings.self, from: data)
        else { return CorrectionSettings() }
        return value
    }

    private static func loadSides() -> SideCorrection {
        let saved = UserDefaults.standard
        if let data = saved.data(forKey: "correctionSides"),
           let value = try? JSONDecoder().decode(SideCorrection.self, from: data) {
            return value
        }
        var value = SideCorrection()
        if let data = saved.data(forKey: "correctionVertical"),
           let old = try? JSONDecoder().decode(VerticalCorrection.self, from: data) {
            value.top.redY = old.redTop
            value.top.blueY = old.blueTop
            value.bottom.redY = old.redBottom
            value.bottom.blueY = old.blueBottom
        }
        return value
    }

    private static func loadColor() -> ColorSettings {
        guard let data = UserDefaults.standard.data(forKey: "color"),
              let value = try? JSONDecoder().decode(ColorSettings.self, from: data)
        else { return ColorSettings() }
        return value
    }

    func gradeUniforms(upscaling: Bool) -> GradeUniforms {
        let c = showOriginal ? ColorSettings() : color
        return GradeUniforms(exposure: c.exposure, contrast: c.contrast, saturation: c.saturation,
                             vibrance: c.vibrance, temperature: c.temperature, tint: c.tint,
                             shadows: c.shadows, highlights: c.highlights, gamma: c.gamma, black: c.black,
                             gainR: c.gainR, gainG: c.gainG, gainB: c.gainB, hue: c.hue,
                             sharpness: c.sharpness, upscaling: upscaling && !showOriginal ? 1 : 0,
                             clarity: showOriginal ? 0 : clarity,
                             split: splitCompare && !showOriginal ? 1 : 0)
    }

    func uniforms(applyCorrection: Bool) -> ChromaUniforms {
        ChromaUniforms(redOffset: SIMD2(correction.redX, correction.redY),
                       blueOffset: SIMD2(correction.blueX, correction.blueY),
                       redRadial: correction.redRadial,
                       blueRadial: correction.blueRadial,
                       filterMode: 2, // sharp (Catmull-Rom)
                       compareMode: applyCorrection && !showOriginal ? 0 : 1,
                       redTop: sides.top.red, redBottom: sides.bottom.red,
                       redLeft: sides.left.red, redRight: sides.right.red,
                       blueTop: sides.top.blue, blueBottom: sides.bottom.blue,
                       blueLeft: sides.left.blue, blueRight: sides.right.blue)
    }

    func log(_ line: String) {
        logLines.append(line)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Keeps a complete Account ID so a failed pairing does not need a new sign-in.
    /// Emptying the field deletes it. The pairing PIN is never kept.
    private func rememberAccountID() {
        let id = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        var parsed = [UInt8](repeating: 0, count: 8)
        if id.isEmpty {
            SecureStore.save(nil, as: "account-id")
        } else if bp_parse_account_id(id, &parsed) {
            SecureStore.save(Data(id.utf8), as: "account-id")
        }
    }

    func pair() {
        Trail.begin("pair")
        let id = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = pairingPin.filter(\.isNumber)
        var parsed = [UInt8](repeating: 0, count: 8)
        guard !trimmedHost.isEmpty else { message = "اكتب عنوان IP لجهاز PS5."; return }
        guard bp_parse_account_id(id, &parsed) else { message = "Account ID غير صحيح (12 خانة Base64)."; return }
        guard digits.count == 8, let pin = UInt32(digits) else { message = "رمز الربط 8 أرقام."; return }

        pairing = true
        message = "جارٍ الربط…"
        Trail.note("input accepted, console IP \(trimmedHost)")
        stream.pair(host: trimmedHost, accountID: id, pin: pin) { [weak self] result in
            guard let self else { return }
            Trail.note("result reached the screen")
            self.pairing = false
            self.stream.finishPairing()
            if let result {
                if ConsoleStore.save(result) {
                    Trail.note("pairing keys saved")
                } else {
                    self.log("تعذر حفظ مفاتيح الربط")
                    Trail.note("could not save pairing keys")
                }
                self.console = result
                self.pairingPin = ""
                self.message = "تم الربط."
            } else {
                self.message = "فشل الربط. تأكد من العنوان والرمز، وراجع السجل."
            }
        }
    }

    func forget() {
        disconnect()
        ConsoleStore.save(nil)
        console = nil
    }

    func wake() {
        guard let console, !trimmedHost.isEmpty else { return }
        stream.wake(host: trimmedHost, console: console) { [weak self] sent in
            self?.message = sent ? "أُرسلت إشارة التشغيل. انتظر قليلاً ثم اتصل." : "تعذر إرسال إشارة التشغيل."
        }
    }

    var stats: StreamStats { stream.stats() }
    private var statsTimer: Timer?

    /// A line in the diagnostic log every five seconds, to see how the video arrives.
    private func followStats(_ on: Bool) {
        statsTimer?.invalidate()
        statsTimer = nil
        guard on else { return }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = self.stats
            Trail.note(String(format: "stats: %.1f Mbps, packet loss %.1f%%, pictures lost %d, %dx%d, shown %d/s",
                              now.mbps, now.loss * 100, now.framesLost, now.width, now.height,
                              self.frames.shownPerSecond))
            if let timing = self.translator.timingNote { Trail.note(timing) }
        }
    }

    func connect() {
        guard let console, !trimmedHost.isEmpty else { message = "اكتب عنوان IP أولاً."; return }
        screenFeed.stop()
        Trail.begin("connect")
        Trail.note("\(height)p, \(fps) fps, HEVC \(hevc), HDR \(hdr && hevc), bitrate \(bitrate) kbps, generated frames \(generatedFrames)")
        upscaler.reset()
        interpolator.reset()
        interpolator.setStreamFramesPerSecond(fps)
        frames.clear()
        pictureText = ""
        link = .connecting
        message = "جارٍ الاتصال…"
        let request = StreamRequest(host: trimmedHost, console: console, height: height, fps: fps, hevc: hevc, hdr: hdr && hevc, bitrate: bitrate)
        translator.reset()
        stream.start(request, onFrame: { [upscaler, translator] picture in
            upscaler.submit(picture) // passes it on to the interpolator
            translator.submit(picture)
        }) { [weak self] error in
            self?.link = .idle
            self?.message = "تعذر بدء الاتصال: \(error)"
        }
    }

    func disconnect() {
        guard link != .idle else { return }
        noteMotion()
        followStats(false)
        stream.stop()
        link = .idle
        needsLoginPin = false
        upscaler.reset()
        interpolator.reset()
        frames.clear()
        translator.reset()
        message = "انقطع الاتصال."
    }

    private func noteMotion() {
        let mbps = stream.stats().mbps
        if mbps > 0 {
            Trail.note("video received \(String(format: "%.1f", mbps)) Mbps, asked \(bitrate) kbps")
        }
        if translator.enabled {
            Trail.note("translation: \(translator.scans) reads, \(translator.translations) lines translated")
        }
        if aiUpscale {
            Trail.note("AI upscaling: \(upscaler.statusText())")
        }
        guard generatedFrames > 0 else { return }
        Trail.note("frame generation: \(interpolator.statusText()); screen draws \(frames.drawsPerSecond)/s, different pictures \(frames.shownPerSecond)/s, dropped \(frames.droppedCount)")
    }

    func submitLoginPin() {
        stream.sendLoginPin(loginPin)
        loginPin = ""
        needsLoginPin = false
    }

    private func handle(_ event: StreamEvent) {
        guard link != .idle else { return }
        switch event {
        case .connected:
            followStats(true)
            link = .streaming
            message = "متصل."
        case .loginPin(let wasWrong):
            needsLoginPin = true
            message = wasWrong ? "رمز الدخول خاطئ." : "الحساب يطلب رمز الدخول."
        case .quit(let isError, let text):
            noteMotion()
            followStats(false)
            stream.stop()
            link = .idle
            upscaler.reset()
            interpolator.reset()
            frames.clear()
            translator.reset()
            message = isError ? "انتهى الاتصال بخطأ: \(text)" : "انتهى الاتصال."
        }
    }
}
