// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreVideo
import QuartzCore
import SwiftUI
import Translation
import Vision

/// Experimental. Reads English text in the picture with Apple's Vision text recognition and
/// translates it to Arabic with Apple's on-device Translation framework. Pictures and text
/// stay on the phone; they are never saved to disk or written to the diagnostic log.
final class SubtitleTranslator: ObservableObject {
    enum Area: Int {
        case subtitles, lowerHalf

        /// Vision's coordinates: 0...1 with the origin at the bottom left.
        var rect: CGRect {
            switch self {
            case .subtitles: return CGRect(x: 0.17, y: 0.02, width: 0.66, height: 0.30)
            case .lowerHalf: return CGRect(x: 0, y: 0, width: 1, height: 0.5)
            }
        }
    }

    private struct Job: Sendable {
        let key: String
        let text: String
        let names: [GameName]
    }

    /// Never saved: every launch starts with it off.
    @Published var enabled = false {
        didSet { if enabled != oldValue { enabledChanged() } }
    }
    @Published var area = Area(rawValue: UserDefaults.standard.integer(forKey: "translationArea")) ?? .subtitles {
        didSet {
            UserDefaults.standard.set(area.rawValue, forKey: "translationArea")
            lock.lock(); region = area.rect; lock.unlock()
        }
    }
    /// Apple's other reading model: quicker, usually less accurate. Offered because a developer
    /// reported that the accurate one got worse on iOS 27.
    @Published var quickReading = UserDefaults.standard.bool(forKey: "translationQuick") {
        didSet {
            UserDefaults.standard.set(quickReading, forKey: "translationQuick")
            lock.lock(); quick = quickReading; lock.unlock()
        }
    }
    /// Apple's quicker translation models, or its larger ones (iOS 26.4 and later).
    @Published var fast = UserDefaults.standard.object(forKey: "translationFast") as? Bool ?? true {
        didSet {
            guard fast != oldValue else { return }
            UserDefaults.standard.set(fast, forKey: "translationFast")
            guard enabled else { return }
            enabled = false // a running session keeps the old choice, so start another
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.enabled = true }
        }
    }
    /// Both are fractions of the screen height.
    @Published var textSize = UserDefaults.standard.object(forKey: "translationSize") as? Double ?? 0.048 {
        didSet { UserDefaults.standard.set(textSize, forKey: "translationSize") }
    }
    @Published var lift = UserDefaults.standard.object(forKey: "translationLift") as? Double ?? 0.24 {
        didSet { UserDefaults.standard.set(lift, forKey: "translationLift") }
    }
    /// The user's own names and words, one "English = عربي" per line.
    @Published var ownNames = UserDefaults.standard.string(forKey: "translationNames") ?? "" {
        didSet {
            UserDefaults.standard.set(ownNames, forKey: "translationNames")
            namesChanged()
            forgetMemory()
        }
    }
    /// Shows a fixed line so size and place can be set without a game.
    @Published var showSample = false
    @Published private(set) var arabic = ""
    @Published private(set) var english = ""
    @Published private(set) var configuration: TranslationSession.Configuration?

    private let queue = DispatchQueue(label: "beastplay.reading", qos: .userInitiated)
    private let lock = NSLock() // guards the six values the video thread reads
    private var active = false
    private var busy = false
    private var lastScan: CFTimeInterval = 0
    private var region = CGRect.zero
    private var quick = false
    private var vocabulary: [String] = [] // helps the reader spell the names

    // Main thread only from here on.
    private var requests: AsyncStream<Job>.Continuation?
    private var memory: [String: String] = [:]
    private var currentKey = ""
    private var misses = 0
    private var problem = ""
    private(set) var scans = 0
    private(set) var translations = 0
    private var readMilliseconds = 0.0
    private var translateMilliseconds = 0.0
    private var names: [GameName] = []
    private var namesKept = 0
    private var namesLost = 0

    init() {
        region = area.rect
        quick = quickReading
        namesChanged()
    }

    private func namesChanged() {
        names = GameName.list(adding: ownNames)
        let words = names.flatMap { $0.english.split(separator: " ").map(String.init) }
        lock.lock(); vocabulary = Array(Set(words)); lock.unlock()
    }

    private func enabledChanged() {
        lock.lock(); active = enabled; lock.unlock()
        problem = ""
        reset()
        if enabled {
            scans = 0
            translations = 0
            namesKept = 0
            namesLost = 0
            configuration = makeConfiguration()
        } else {
            configuration = nil
            requests?.finish()
            requests = nil
        }
        Trail.note("translation \(enabled ? "on" : "off")")
    }

    private func makeConfiguration() -> TranslationSession.Configuration {
        let source = Locale.Language(identifier: "en")
        let target = Locale.Language(identifier: "ar")
        #if !BP_SDK_BEFORE_27
        if #available(iOS 26.4, *) {
            return TranslationSession.Configuration(source: source, target: target,
                                                    preferredStrategy: fast ? .lowLatency : .highFidelity)
        }
        #endif
        return TranslationSession.Configuration(source: source, target: target)
    }

    /// Times only, never the text, for the diagnostic log.
    var timingNote: String? {
        guard enabled, scans > 0 else { return nil }
        return String(format: "stats: translation %@, reading %.0f ms, translating %.0f ms, %d readings, %d lines",
                      fast ? "fast" : "fine", readMilliseconds, translateMilliseconds, scans, translations)
    }

    /// Takes the text off the screen, for a stream that starts or ends.
    func reset() {
        arabic = ""
        english = ""
        currentKey = ""
        misses = 0
    }

    func forgetMemory() {
        memory.removeAll()
        reset()
    }

    /// Called from the video thread with every decoded frame; reads at most ten a second,
    /// and never starts a reading before the last one has finished.
    func submit(_ buffer: CVPixelBuffer) {
        lock.lock()
        let now = CACurrentMediaTime()
        guard active, !busy, now - lastScan >= 0.1 else {
            lock.unlock()
            return
        }
        busy = true
        lastScan = now
        let area = region
        let level: VNRequestTextRecognitionLevel = quick ? .fast : .accurate
        let words = vocabulary
        lock.unlock()
        queue.async { [weak self] in self?.scan(buffer, area: area, level: level, words: words) }
    }

    private func scan(_ buffer: CVPixelBuffer, area: CGRect, level: VNRequestTextRecognitionLevel,
                      words: [String]) {
        let started = CACurrentMediaTime()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = true
        request.customWords = words
        request.minimumTextHeight = 0.02 // smaller print than subtitles is not looked for
        request.regionOfInterest = area
        var text = ""
        var failure = ""
        do {
            try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
            let observations: [VNRecognizedTextObservation] = request.results ?? []
            let lines = Self.inReadingOrder(observations)
                .compactMap { $0.topCandidates(1).first }
                .filter { $0.confidence >= 0.35 && $0.string.filter(\.isLetter).count >= 2 }
                .map { $0.string }
            text = lines.joined(separator: " ")
        } catch {
            failure = "تعذرت قراءة النص: \(error.localizedDescription)"
        }
        let milliseconds = (CACurrentMediaTime() - started) * 1000
        DispatchQueue.main.async { [weak self] in
            self?.read(text, milliseconds: milliseconds, failure: failure)
        }
    }

    /// Top row first, and left to right inside a row: the reader can return one printed line
    /// in two pieces, and their order matters to the translation.
    private static func inReadingOrder(_ found: [VNRecognizedTextObservation]) -> [VNRecognizedTextObservation] {
        var rows: [[VNRecognizedTextObservation]] = []
        for piece in found.sorted(by: { $0.boundingBox.midY > $1.boundingBox.midY }) {
            if let first = rows.last?.first,
               first.boundingBox.midY - piece.boundingBox.midY < first.boundingBox.height * 0.5 {
                rows[rows.count - 1].append(piece)
            } else {
                rows.append([piece])
            }
        }
        return rows.flatMap { row in row.sorted { $0.boundingBox.minX < $1.boundingBox.minX } }
    }

    private func read(_ text: String, milliseconds: Double, failure: String) {
        lock.lock(); busy = false; lock.unlock()
        guard enabled else { return }
        scans += 1
        readMilliseconds = readMilliseconds == 0 ? milliseconds : readMilliseconds * 0.9 + milliseconds * 0.1
        if !failure.isEmpty { problem = failure }

        let key = String(text.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(300))
        if key.count < 3 {
            misses += 1
            if misses >= 5 { reset() } // the line left the screen
            return
        }
        misses = 0
        if Self.nearlyEqual(key, currentKey) { return }
        currentKey = key
        english = String(text.prefix(300))
        if let known = memory[key] {
            arabic = known
        } else {
            requests?.yield(Job(key: key, text: english, names: names))
        }
    }

    /// Reading the same line twice can differ by a letter or two; that is not a new line.
    private static func nearlyEqual(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = Array(a), y = Array(b)
        let longest = max(x.count, y.count)
        let allowed = longest / 10
        guard !x.isEmpty, !y.isEmpty, abs(x.count - y.count) <= allowed else { return false }
        var row = Array(0...y.count) // edit distance, one row at a time
        for i in 1...x.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...y.count {
                let above = row[j]
                row[j] = min(above + 1, row[j - 1] + 1, diagonal + (x[i - 1] == y[j - 1] ? 0 : 1))
                diagonal = above
            }
        }
        return row[y.count] <= allowed
    }

    /// Runs inside the view's translation task for as long as translation stays on.
    func serve(_ session: TranslationSession) async {
        do {
            // Asks the user to download the languages if they are missing.
            try await session.prepareTranslation()
        } catch {
            let text = "تعذر تجهيز اللغتين: \(error.localizedDescription). أطفئ الترجمة وشغّلها لتعيد المحاولة."
            await MainActor.run {
                self.problem = text
                Trail.note("translation languages not ready")
            }
            return
        }
        // The first translation loads the model; do it before a line is waiting.
        _ = try? await session.translate("Wait here.")
        let jobs = await MainActor.run { () -> AsyncStream<Job> in
            let (stream, continuation) = AsyncStream.makeStream(of: Job.self, bufferingPolicy: .bufferingNewest(1))
            self.requests = continuation
            self.problem = ""
            self.reset() // read the line on screen again
            return stream
        }
        for await job in jobs {
            let started = CACurrentMediaTime()
            do {
                // Names are put in Arabic letters before translating. If the model drops one of
                // them or leaves English letters behind, its ordinary translation is used.
                let (prepared, expected) = GameName.write(job.names, into: job.text)
                var result = ""
                var kept = false
                if !expected.isEmpty,
                   let attempt = try? await session.translate(prepared).targetText,
                   expected.allSatisfy({ attempt.contains($0) }),
                   attempt.range(of: "[A-Za-z]", options: .regularExpression) == nil {
                    result = attempt
                    kept = true
                } else {
                    result = try await session.translate(job.text).targetText
                }
                let milliseconds = (CACurrentMediaTime() - started) * 1000
                let outcome: Bool? = expected.isEmpty ? nil : kept
                let line = result
                await MainActor.run { self.translated(job.key, line, milliseconds, namesKept: outcome) }
            } catch {
                let text = "تعذرت الترجمة: \(error.localizedDescription)"
                await MainActor.run {
                    self.problem = text
                    if self.currentKey == job.key { self.arabic = "" }
                }
            }
        }
    }

    private func translated(_ key: String, _ result: String, _ milliseconds: Double, namesKept outcome: Bool?) {
        translations += 1
        if let outcome {
            if outcome { namesKept += 1 } else { namesLost += 1 }
        }
        translateMilliseconds = translateMilliseconds == 0
            ? milliseconds : translateMilliseconds * 0.9 + milliseconds * 0.1
        if memory.count >= 500 { memory.removeAll() }
        memory[key] = result
        if enabled && currentKey == key {
            problem = ""
            arabic = result
        }
    }

    var statusText: String {
        if !enabled { return "متوقفة" }
        if !problem.isEmpty { return problem }
        if requests == nil { return "تجهّز اللغتين… قد يطلب الآيفون تنزيلهما" }
        if scans == 0 { return "تنتظر الفيديو" }
        return String(format: "تعمل. قراءة النص %.0f ms، الترجمة %.0f ms. قرأت %d مرة، ترجمت %d سطر. أسطر فيها أسماء: حُفظت %d، لم تُحفظ %d",
                      readMilliseconds, translateMilliseconds, scans, translations, namesKept, namesLost)
    }
}

/// A name or word with the Arabic spelling it should get.
struct GameName: Sendable {
    let english: String
    let arabic: String

    /// GTA VI names published before its release; the Arabic spellings are ours.
    private static let builtIn: [(String, String)] = [
        ("Jason Duval", "جيسون دوفال"), ("Lucia Caminos", "لوسيا كامينوس"),
        ("Cal Hampton", "كال هامبتون"), ("Boobie Ike", "بوبي آيك"),
        ("Dre'Quan Priest", "دريكوان بريست"), ("Raul Bautista", "راؤول باوتيستا"),
        ("Brian Heder", "براين هيدر"), ("Lori Heder", "لوري هيدر"),
        ("Real Dimez", "ريل دايمز"), ("Bae-Luxe", "باي لوكس"), ("Vice City", "فايس سيتي"),
        ("Jason", "جيسون"), ("Lucia", "لوسيا"), ("Cal", "كال"), ("Boobie", "بوبي"),
        ("Dre'Quan", "دريكوان"), ("Raul", "راؤول"), ("Brian", "براين"), ("Roxy", "روكسي"),
        ("Leonida", "ليونيدا"), ("Duval", "دوفال"), ("Caminos", "كامينوس"),
    ]

    /// The built-in names plus the user's lines, which win. Longest first, so that a full
    /// name is replaced before its parts.
    static func list(adding text: String) -> [GameName] {
        var found: [String: String] = [:]
        for (english, arabic) in builtIn { found[english] = arabic }
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty { found[parts[0]] = parts[1] }
        }
        return found.map { GameName(english: $0.key, arabic: $0.value) }
            .sorted { $0.english.count > $1.english.count }
    }

    /// The line with known names written in Arabic, and the spellings that were put in.
    static func write(_ names: [GameName], into text: String) -> (String, [String]) {
        var line = text.replacingOccurrences(of: "\u{2019}", with: "'")
        var used: [String] = []
        for name in names {
            // Whole words only, and capitals count: "Cal" must not change "call".
            let pattern = "(?<![A-Za-z])" + NSRegularExpression.escapedPattern(for: name.english) + "(?![A-Za-z])"
            if line.range(of: pattern, options: .regularExpression) != nil {
                line = line.replacingOccurrences(
                    of: pattern, with: NSRegularExpression.escapedTemplate(for: name.arabic),
                    options: .regularExpression)
                used.append(name.arabic)
            }
        }
        return (line, used)
    }
}

/// The Arabic line drawn over the picture, on the glasses or on the phone.
struct SubtitleOverlay: View {
    @ObservedObject var translator: SubtitleTranslator

    var body: some View {
        GeometryReader { screen in
            let line = translator.showSample ? "هذا سطر تجريبي لضبط مكان الترجمة وحجمها"
                : translator.enabled ? translator.arabic : ""
            let height = screen.size.height
            let size = max(CGFloat(9), height * CGFloat(translator.textSize))
            VStack {
                Spacer(minLength: 0)
                if !line.isEmpty {
                    Text(line)
                        .font(.system(size: size, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, height * 0.015)
                        .padding(.vertical, height * 0.008)
                        .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: screen.size.width * 0.85)
                        .environment(\.layoutDirection, .rightToLeft)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, height * CGFloat(translator.lift))
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
