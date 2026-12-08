// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import CoreVideo
import Foundation

/// Everything one session's C callbacks need.
private final class StreamContext {
    let decoder: VideoDecoder
    let audio = AudioPlayer()
    var sawVideo = false // touched only by chiaki's video thread
    /// Decoding runs here, so the thread that reads the network is never held up by it.
    let decodeQueue = DispatchQueue(label: "beastplay.decode", qos: .userInteractive)
    private let lock = NSLock() // guards the two values below
    private var failed = false
    private var waiting = 0

    init(hevc: Bool, hdr: Bool, onFrame: @escaping (CVPixelBuffer) -> Void) {
        decoder = VideoDecoder(hevc: hevc, tenBit: hdr, onFrame: onFrame)
    }

    /// Takes a copy of one encoded picture. False tells chiaki it was not used: the decoder
    /// failed on an earlier one, or has fallen far behind.
    func decodeLater(_ data: Data) -> Bool {
        lock.lock()
        let accepted = !failed && waiting < 8
        failed = false
        if accepted { waiting += 1 }
        lock.unlock()
        guard accepted else { return false }
        decodeQueue.async { [self] in
            let decoded = data.withUnsafeBytes { raw -> Bool in
                guard let start = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
                return decoder.decode(start, count: raw.count)
            }
            lock.lock()
            waiting -= 1
            if !decoded { failed = true }
            lock.unlock()
        }
        return true
    }
}

private final class PairingContext {
    let completion: (PairedConsole?) -> Void

    init(completion: @escaping (PairedConsole?) -> Void) {
        self.completion = completion
    }
}

struct StreamRequest {
    var host: String
    var console: PairedConsole
    var height: Int
    var fps: Int
    var hevc: Bool
    var hdr: Bool
    var bitrate: Int // kbps, 0 for the default
}

struct StreamStats {
    var mbps = 0.0
    var loss = 0.0 // 0...1
    var framesLost = 0
    var width = 0
    var height = 0
}

enum StreamEvent {
    case connected
    case loginPin(wasWrong: Bool)
    case quit(isError: Bool, text: String)
}

/// Owns the chiaki session. Call from the main thread.
final class StreamController {
    private let queue = DispatchQueue(label: "beastplay.session") // blocking chiaki calls
    private let lock = NSLock()
    private var session: OpaquePointer?
    private var context: Unmanaged<StreamContext>?
    private var pairing: OpaquePointer?
    private var pairingContext: Unmanaged<PairingContext>?

    /// Set once by AppModel; the C event callback reaches it on the main thread.
    static var onEvent: ((StreamEvent) -> Void)?

    // MARK: session

    func start(_ request: StreamRequest, onFrame: @escaping (CVPixelBuffer) -> Void,
               failure: @escaping (String) -> Void) {
        stop()
        queue.async { [self] in
            let context = Unmanaged.passRetained(StreamContext(hevc: request.hevc, hdr: request.hdr, onFrame: onFrame))
            var params = BPConnectParams()
            withUnsafeMutableBytes(of: &params.regist_key) { $0.copyBytes(from: request.console.registKey.prefix($0.count)) }
            withUnsafeMutableBytes(of: &params.rp_key) { $0.copyBytes(from: request.console.rpKey.prefix($0.count)) }
            params.height = Int32(request.height)
            params.fps = Int32(request.fps)
            params.hevc = request.hevc
            params.hdr = request.hdr
            params.bitrate_kbps = .init(request.bitrate)
            params.user = context.toOpaque()
            params.video = { user, buffer, size, _ in
                guard let user, let buffer else { return true }
                let context = Unmanaged<StreamContext>.fromOpaque(user).takeUnretainedValue()
                if !context.sawVideo {
                    context.sawVideo = true
                    Trail.note("first video data, \(size) bytes")
                }
                return context.decodeLater(Data(bytes: buffer, count: Int(size)))
            }
            params.audio_format = { user, channels, rate in
                guard let user else { return }
                let context = Unmanaged<StreamContext>.fromOpaque(user).takeUnretainedValue()
                Trail.note("audio format \(channels) ch, \(rate) Hz")
                context.audio.configure(channels: Int(channels), rate: Double(rate))
                Trail.note("audio ready")
            }
            params.audio = { user, pcm, frames in
                guard let user, let pcm else { return }
                let context = Unmanaged<StreamContext>.fromOpaque(user).takeUnretainedValue()
                context.audio.push(pcm, frames: Int(frames))
            }
            params.event = { _, event, code, text in
                let message = text.map { String(cString: $0) } ?? ""
                let value: StreamEvent
                switch Int(event) {
                case Int(BP_EVENT_CONNECTED): value = .connected
                case Int(BP_EVENT_LOGIN_PIN): value = .loginPin(wasWrong: code != 0)
                case Int(BP_EVENT_QUIT): value = .quit(isError: bp_quit_is_error(code), text: message)
                default: return
                }
                Trail.note("session event \(event), code \(code) \(message)")
                DispatchQueue.main.async { StreamController.onEvent?(value) }
            }
            params.log = { _, _, message in
                guard let message else { return }
                let line = String(cString: message)
                Trail.note(line)
                DispatchQueue.main.async { AppModel.shared.log(line) }
            }

            var created: OpaquePointer?
            Trail.note("starting session")
            let result = request.host.withCString { host -> Int32 in
                params.host = host
                return bp_session_start(&params, &created)
            }
            Trail.note("session start returned \(result)")
            guard result == 0, let created else {
                context.release()
                let text = String(cString: bp_error_string(result))
                DispatchQueue.main.async { failure(text) }
                return
            }
            lock.lock()
            session = created
            self.context = context
            lock.unlock()
        }
    }

    func stop() {
        queue.async { [self] in
            lock.lock()
            let old = session
            let oldContext = context
            session = nil
            context = nil
            lock.unlock()
            guard let old else { return }
            bp_session_free(old) // joins the threads, so no callback can run afterwards
            oldContext?.takeUnretainedValue().decodeQueue.sync {} // let queued pictures finish
            oldContext?.takeUnretainedValue().audio.stop()
            oldContext?.release()
        }
    }

    func send(_ pad: PadState) {
        lock.lock(); defer { lock.unlock() }
        guard let session else { return }
        _ = bp_session_set_controller(session, pad.buttons, pad.l2, pad.r2,
                                      pad.leftX, pad.leftY, pad.rightX, pad.rightY)
    }

    /// How the video is arriving; zeros until known.
    func stats() -> StreamStats {
        lock.lock(); defer { lock.unlock() }
        guard let session else { return StreamStats() }
        var raw = BPStats()
        bp_session_stats(session, &raw)
        return StreamStats(mbps: raw.mbps, loss: raw.packet_loss, framesLost: Int(raw.frames_lost),
                           width: Int(raw.width), height: Int(raw.height))
    }

    func sendLoginPin(_ pin: String) {
        lock.lock(); defer { lock.unlock() }
        guard let session else { return }
        _ = pin.withCString { bp_session_set_login_pin(session, $0) }
    }

    // MARK: pairing and wake

    func pair(host: String, accountID: String, pin: UInt32, completion: @escaping (PairedConsole?) -> Void) {
        queue.async { [self] in
            endPairing()
            let context = Unmanaged.passRetained(PairingContext(completion: completion))
            var created: OpaquePointer?
            Trail.note("starting pairing")
            let result = bp_regist_start(host, accountID, pin, context.toOpaque(), { user, success, registered in
                Trail.note("pairing finished, success \(success)")
                guard let user else { return }
                let context = Unmanaged<PairingContext>.fromOpaque(user).takeUnretainedValue()
                var console: PairedConsole?
                if success, let registered {
                    let value = registered.pointee
                    let name = withUnsafeBytes(of: value.nickname) {
                        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
                    }
                    console = PairedConsole(
                        nickname: name,
                        registKey: withUnsafeBytes(of: value.regist_key) { Data($0) },
                        rpKey: withUnsafeBytes(of: value.rp_key) { Data($0) })
                }
                let completion = context.completion
                Trail.note("handing the result to the screen")
                DispatchQueue.main.async { completion(console) }
            }, { _, _, message in
                guard let message else { return }
                let line = String(cString: message)
                Trail.note(line)
                DispatchQueue.main.async { AppModel.shared.log(line) }
            }, &created)
            Trail.note("pairing start returned \(result)")

            guard result == 0, let created else {
                context.release()
                DispatchQueue.main.async { completion(nil) }
                return
            }
            pairing = created
            pairingContext = context
        }
    }

    func finishPairing() {
        queue.async { [self] in endPairing() }
    }

    private func endPairing() { // on `queue`
        guard let pairing else { return }
        bp_regist_free(pairing)
        Trail.note("pairing closed")
        pairingContext?.release()
        self.pairing = nil
        pairingContext = nil
    }

    func wake(host: String, console: PairedConsole, completion: @escaping (Bool) -> Void) {
        queue.async {
            var key = [UInt8](repeating: 0, count: 16)
            for (index, byte) in console.registKey.prefix(16).enumerated() { key[index] = byte }
            let result = bp_wake(host, key)
            DispatchQueue.main.async { completion(result == 0) }
        }
    }
}
