// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import AVFoundation

/// Plays the decoded PCM with a bounded queue so delay cannot keep growing.
final class AudioPlayer: @unchecked Sendable {
    private static let scratchSamples = 16384
    private let ring = bp_ring_create(48000 * 2)
    private let scratch = UnsafeMutablePointer<Int16>.allocate(capacity: AudioPlayer.scratchSamples)
    private var channels = 2            // chiaki's audio thread
    private var engine: AVAudioEngine?  // main thread

    deinit {
        engine?.stop()
        bp_ring_free(ring)
        scratch.deallocate()
    }

    /// Called by chiaki before the first audio frame.
    func configure(channels: Int, rate: Double) {
        guard channels == 1 || channels == 2, rate > 0 else { return }
        self.channels = channels
        DispatchQueue.main.async { self.start(channels: channels, rate: rate) }
    }

    func push(_ pcm: UnsafePointer<Int16>, frames: Int) {
        _ = bp_ring_write(ring, pcm, frames * channels)
    }

    func stop() {
        DispatchQueue.main.async {
            self.engine?.stop()
            self.engine = nil
        }
    }

    private func start(channels: Int, rate: Double) {
        engine?.stop()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            AppModel.shared.log("إعداد الصوت: \(error.localizedDescription)")
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate,
                                         channels: AVAudioChannelCount(channels)) else { return }
        let ring = self.ring
        let scratch = self.scratch
        let target = Int(rate * 0.04) * channels   // about 40 ms queued
        let limit = Int(rate * 0.10) * channels    // drop old audio beyond 100 ms

        let source = AVAudioSourceNode(format: format) { _, _, frameCount, list -> OSStatus in
            let queued = Int(bp_ring_available(ring))
            if queued > limit {
                bp_ring_skip(ring, queued - target)
            }
            let wanted = min(Int(frameCount) * channels, AudioPlayer.scratchSamples)
            let got = Int(bp_ring_read(ring, scratch, wanted))
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for (channel, buffer) in buffers.enumerated() {
                guard let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in 0..<Int(frameCount) {
                    let index = frame * channels + channel
                    out[frame] = index < got ? Float(scratch[index]) / 32768 : 0
                }
            }
            return noErr
        }

        let engine = AVAudioEngine()
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            self.engine = engine
        } catch {
            AppModel.shared.log("تعذر تشغيل الصوت: \(error.localizedDescription)")
        }
    }
}
