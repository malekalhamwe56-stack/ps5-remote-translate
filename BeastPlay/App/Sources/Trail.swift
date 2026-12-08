// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import Foundation

/// A short on-device record of the last pairing, sign-in or connection attempt. It survives
/// the app closing, for the cases where iOS writes no crash report. It stays on the phone
/// until the user copies it. Never write the password, PIN, Account ID, keys or tokens here.
enum Trail {
    private static let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("trail.log")
    private static let lock = NSLock()
    private static var descriptor: Int32 = -1
    private static var lines = 0
    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    /// Starts a new record, replacing the previous attempt.
    static func begin(_ title: String) {
        reopen(truncate: true)
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        note("\(title) | build \(build) | \(ProcessInfo.processInfo.operatingSystemVersionString)")
    }

    /// Continues the existing record after a fresh launch.
    static func resume() {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        reopen(truncate: false)
        note("--- app launched again ---")
    }

    /// Safe to call from any thread.
    static func note(_ line: String) {
        // The library dumps raw console messages as hex rows; they are noise and not needed.
        if line.hasPrefix("offset ") || line.hasPrefix("    ") { return }
        // The console's session identifier is not needed for diagnosis.
        let hidden = line.range(of: "session id", options: .caseInsensitive) != nil
        let text = "\(clock.string(from: Date())) \(hidden ? "(line hidden)" : line)\n"
        lock.lock(); defer { lock.unlock() }
        // Stream measurements keep their room even when warnings have filled the record.
        guard descriptor >= 0, lines < (line.hasPrefix("stats:") ? 4000 : 3000) else { return }
        lines += 1
        text.withCString { _ = write(descriptor, $0, strlen($0)) }
    }

    static func contents() -> String {
        guard let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        closeFile()
        try? FileManager.default.removeItem(at: url)
    }

    private static func reopen(truncate: Bool) {
        lock.lock(); defer { lock.unlock() }
        closeFile()
        let flags = O_WRONLY | O_CREAT | O_APPEND | (truncate ? O_TRUNC : 0)
        descriptor = open(url.path, flags, S_IRUSR | S_IWUSR)
        lines = 0
        bp_set_trail_fd(descriptor)
    }

    private static func closeFile() { // with `lock` held
        bp_set_trail_fd(-1)
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
    }
}
