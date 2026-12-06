import SwiftUI
import Translation
import UniformTypeIdentifiers

struct SubtitleCue: Identifiable, Equatable {
    let id = UUID()
    let number: Int
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

enum SubtitleParserError: Error, LocalizedError {
    case noValidCues
    case invalidTimecode(String)
    case invalidTiming(Int)

    var errorDescription: String? {
        switch self {
        case .noValidCues:
            return "لم يتم العثور على مقاطع ترجمة صالحة في الملف."
        case .invalidTimecode(let value):
            return "صيغة التوقيت غير صالحة: \(value)"
        case .invalidTiming(let number):
            return "وقت نهاية المقطع يجب أن يكون بعد بدايته (المقطع \(number))."
        }
    }
}

enum SubtitleParser {
    static func parse(_ source: String) throws -> [SubtitleCue] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []

        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingParts = lines[timingIndex].components(separatedBy: "-->")
            guard timingParts.count == 2 else {
                throw SubtitleParserError.invalidTimecode(lines[timingIndex])
            }
            let startToken = timingParts[0].trimmingCharacters(in: .whitespaces)
            let endToken = timingParts[1].split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            guard let start = parseTime(startToken), let end = parseTime(endToken) else {
                throw SubtitleParserError.invalidTimecode(lines[timingIndex])
            }

            let cueNumber = Int(lines[..<timingIndex].last?.trimmingCharacters(in: .whitespaces) ?? "") ?? (cues.count + 1)
            guard end > start else { throw SubtitleParserError.invalidTiming(cueNumber) }
            let body = lines.dropFirst(timingIndex + 1)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            cues.append(SubtitleCue(number: cueNumber, start: start, end: end, text: body))
        }

        guard !cues.isEmpty else { throw SubtitleParserError.noValidCues }
        return cues
    }

    static func exportSRT(_ cues: [SubtitleCue], translations: [UUID: String] = [:]) -> String {
        cues.enumerated().map { offset, cue in
            let text = translations[cue.id] ?? cue.text
            return "\(offset + 1)\n\(srtTime(cue.start)) --> \(srtTime(cue.end))\n\(text)"
        }.joined(separator: "\n\n") + "\n"
    }

    private static func parseTime(_ raw: String) -> TimeInterval? {
        let normalized = raw.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let seconds = Double(parts.last ?? "") else { return nil }
        let minutesIndex = parts.count - 2
        guard let minutes = Double(parts[minutesIndex]) else { return nil }
        let hours: Double
        if parts.count == 3 {
            guard let value = Double(parts[0]) else { return nil }
            hours = value
        } else {
            hours = 0
        }
        guard seconds >= 0, seconds < 60, minutes >= 0, minutes < 60 else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }

    private static func srtTime(_ value: TimeInterval) -> String {
        let milliseconds = max(0, Int((value * 1000).rounded()))
        let hours = milliseconds / 3_600_000
        let minutes = (milliseconds % 3_600_000) / 60_000
        let seconds = (milliseconds % 60_000) / 1000
        let fraction = milliseconds % 1000
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, seconds, fraction)
    }
}

@main
struct PS5RemoteTranslateApp: App {
    var body: some Scene {
        WindowGroup {
            SubtitleWorkspaceView()
        }
    }
}

struct SubtitleWorkspaceView: View {
    @State private var cues: [SubtitleCue] = []
    @State private var translated: [UUID: String] = [:]
    @State private var targetLanguage = "ar"
    @State private var translationConfiguration: TranslationSession.Configuration?
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var fileName = "translated-subtitles"

    private let languages: [(code: String, name: String)] = [
        ("ar", "العربية"), ("en", "الإنجليزية"), ("nl", "الهولندية"),
        ("fr", "الفرنسية"), ("de", "الألمانية"), ("ja", "اليابانية")
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                header
                if cues.isEmpty {
                    ContentUnavailableView(
                        "حمّل ملف ترجمة",
                        systemImage: "captions.bubble",
                        description: Text("يدعم النموذج ملفات SRT وWebVTT النصية")
                    )
                } else {
                    cueList
                }
                controls
            }
            .padding()
            .navigationTitle("ترجمة اللعبة")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("فتح ملف") { showingImporter = true }
                }
            }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.plainText]) { result in
                loadSubtitleFile(result)
            }
            .fileExporter(
                isPresented: $showingExporter,
                document: SubtitleTextDocument(text: SubtitleParser.exportSRT(cues, translations: translated)),
                contentType: .plainText,
                defaultFilename: fileName
            ) { result in
                if case .failure(let error) = result { showError(error.localizedDescription) }
            }
            .translationTask(translationConfiguration) { session in
                guard !cues.isEmpty else { return }
                do {
                    var output: [UUID: String] = [:]
                    for cue in cues {
                        let response = try await session.translate(cue.text)
                        output[cue.id] = response.targetText
                    }
                    translated = output
                } catch {
                    showError("تعذرت الترجمة على هذا الجهاز أو لزوج اللغات المختار: \(error.localizedDescription)")
                }
            }
            .alert("تعذر إكمال العملية", isPresented: $showingError) {
                Button("حسناً", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("استورد ملف الترجمة، ترجم المقاطع، ثم احفظها كـ SRT")
                .font(.headline)
            Text("الترجمة تستخدم إطار Apple Translation على الجهاز. تحتاج iOS 18 أو أحدث، وقد يتطلب زوج اللغات تنزيل نموذج أو قد لا يكون متاحاً على جهازك.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cueList: some View {
        List(cues) { cue in
            VStack(alignment: .leading, spacing: 6) {
                Text("\(timeLabel(cue.start)) – \(timeLabel(cue.end))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(translated[cue.id] ?? cue.text)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
        }
        .listStyle(.plain)
        .overlay(alignment: .topLeading) {
            Text("\(cues.count) مقطع")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.top, 4)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Picker("لغة الترجمة", selection: $targetLanguage) {
                ForEach(languages, id: \.code) { language in
                    Text(language.name).tag(language.code)
                }
            }
            .pickerStyle(.menu)

            HStack {
                Button("ترجم") {
                    translated = [:]
                    translationConfiguration = TranslationSession.Configuration(
                        source: nil,
                        target: Locale.Language(identifier: targetLanguage)
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(cues.isEmpty)

                Button("احفظ SRT") { showingExporter = true }
                    .buttonStyle(.bordered)
                    .disabled(cues.isEmpty)
            }
            Text("هذا النموذج يترجم ملف الترجمة فقط؛ لم يُربط بعد ببث PS5 أو قراءة النص من صورة اللعبة.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private func loadSubtitleFile(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let contents = try String(contentsOf: url, encoding: .utf8)
            cues = try SubtitleParser.parse(contents)
            translated = [:]
            fileName = url.deletingPathExtension().lastPathComponent + "-translated"
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func showError(_ message: String) {
        errorMessage = message
        showingError = true
    }

    private func timeLabel(_ value: TimeInterval) -> String {
        let totalSeconds = max(0, Int(value))
        return String(format: "%02d:%02d:%02d", totalSeconds / 3600, (totalSeconds % 3600) / 60, totalSeconds % 60)
    }
}

struct SubtitleTextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    static var writableContentTypes: [UTType] { [.plainText] }

    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
