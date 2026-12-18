#if os(iOS)
import AVFoundation
import CoreMedia
import Foundation
import MediaToolbox
import os
import YTPCore
import YTPPlayback

/// Live audio DSP settings applied by `AudioMixProcessor`'s `MTAudioProcessingTap`.
struct AudioMixSettings: Equatable, Hashable, Sendable {
    var eqEnabled: Bool
    var eqBands: [Double]
    var loudnessNormalization: Bool
    var loudnessDb: Double?
    var monoAudio: Bool
    var stereoBalance: Double

    init(
        eqEnabled: Bool = false,
        eqBands: [Double] = EQPreset.flat.defaultBands,
        loudnessNormalization: Bool = true,
        loudnessDb: Double? = nil,
        monoAudio: Bool = false,
        stereoBalance: Double = 0.0
    ) {
        self.eqEnabled = eqEnabled
        self.eqBands = EQPreset.clampedBands(eqBands)
        self.loudnessNormalization = loudnessNormalization
        self.loudnessDb = loudnessDb
        self.monoAudio = monoAudio
        self.stereoBalance = min(1.0, max(-1.0, stereoBalance))
    }

    init(device: DevicePrefs, loudnessDb: Double? = nil) {
        self.init(
            eqEnabled: device.eqEnabled,
            eqBands: device.eqBands,
            loudnessNormalization: device.loudnessNormalization,
            loudnessDb: loudnessDb,
            monoAudio: device.monoAudio,
            stereoBalance: device.stereoBalance
        )
    }

    var dspSettings: AudioDSPSettings {
        AudioDSPSettings(
            eqEnabled: eqEnabled,
            eqBands: eqBands,
            loudnessNormalization: loudnessNormalization,
            loudnessDb: loudnessDb,
            monoAudio: monoAudio,
            stereoBalance: stereoBalance
        )
    }
}

/// Allocation-free POD representation stored inside `LiveAudioDSPBox` so the real-time audio render thread
/// never touches heap memory or ARC reference counts.
private struct FixedAudioMixState: Sendable {
    var eqEnabled: Bool
    var g0: Double
    var g1: Double
    var g2: Double
    var g3: Double
    var g4: Double
    var g5: Double
    var loudnessNormalization: Bool
    var hasLoudnessDb: Bool
    var loudnessDb: Double
    var monoAudio: Bool
    var stereoBalance: Double

    init(_ s: AudioMixSettings) {
        let b = EQPreset.clampedBands(s.eqBands)
        self.eqEnabled = s.eqEnabled
        self.g0 = b[0]
        self.g1 = b[1]
        self.g2 = b[2]
        self.g3 = b[3]
        self.g4 = b[4]
        self.g5 = b[5]
        self.loudnessNormalization = s.loudnessNormalization
        self.hasLoudnessDb = s.loudnessDb != nil
        self.loudnessDb = s.loudnessDb ?? 0
        self.monoAudio = s.monoAudio
        self.stereoBalance = min(1.0, max(-1.0, s.stereoBalance))
    }

    var mixSettings: AudioMixSettings {
        AudioMixSettings(
            eqEnabled: eqEnabled,
            eqBands: [g0, g1, g2, g3, g4, g5],
            loudnessNormalization: loudnessNormalization,
            loudnessDb: hasLoudnessDb ? loudnessDb : nil,
            monoAudio: monoAudio,
            stereoBalance: stereoBalance
        )
    }
}

/// Thread-safe box sharing live DSP settings between the main thread and CoreAudio's real-time render thread.
final class LiveAudioDSPBox: Sendable {
    private let lock: OSAllocatedUnfairLock<FixedAudioMixState>

    init(_ settings: AudioMixSettings = AudioMixSettings()) {
        self.lock = OSAllocatedUnfairLock(initialState: FixedAudioMixState(settings))
    }

    convenience init(device: DevicePrefs, loudnessDb: Double? = nil) {
        self.init(AudioMixSettings(device: device, loudnessDb: loudnessDb))
    }

    var settings: AudioMixSettings {
        get { lock.withLock { $0.mixSettings } }
        set { update(newValue) }
    }

    func update(_ settings: AudioMixSettings) {
        let next = FixedAudioMixState(settings)
        lock.withLock { $0 = next }
    }

    /// Updates user-controlled DSP settings from `DevicePrefs` while preserving the current track's `loudnessDb`.
    func update(device: DevicePrefs) {
        let bands = EQPreset.clampedBands(device.eqBands)
        lock.withLock { state in
            state.eqEnabled = device.eqEnabled
            state.g0 = bands[0]
            state.g1 = bands[1]
            state.g2 = bands[2]
            state.g3 = bands[3]
            state.g4 = bands[4]
            state.g5 = bands[5]
            state.loudnessNormalization = device.loudnessNormalization
            state.monoAudio = device.monoAudio
            state.stereoBalance = min(1.0, max(-1.0, device.stereoBalance))
        }
    }

    func setLoudnessDb(_ loudnessDb: Double?) {
        lock.withLock { state in
            state.hasLoudnessDb = loudnessDb != nil
            state.loudnessDb = loudnessDb ?? 0
        }
    }

    /// Non-blocking read for the real-time audio render thread; returns `nil` if momentarily contended.
    fileprivate func tryReadFixedState() -> FixedAudioMixState? {
        lock.withLockIfAvailable { $0 }
    }

    fileprivate func readFixedState() -> FixedAudioMixState {
        lock.withLock { $0 }
    }
}

/// Per-tap DSP context retained by `MTAudioProcessingTap` for the lifetime of an `AVPlayerItem`'s audio mix.
private final class AudioTapContext {
    let box: LiveAudioDSPBox
    var processor: AudioDSPProcessor
    var cachedState: FixedAudioMixState
    var sampleRate: Double = 44_100
    var channelCount: UInt32 = 2
    var isFloat: Bool = true
    var isNonInterleaved: Bool = true

    init(box: LiveAudioDSPBox) {
        self.box = box
        let initial = box.readFixedState()
        self.cachedState = initial
        self.processor = AudioDSPProcessor(sampleRate: 44_100)
        applyFixedState(initial)
    }

    func prepare(format: AudioStreamBasicDescription) {
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 44_100
        channelCount = format.mChannelsPerFrame
        isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        isNonInterleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let state = box.readFixedState()
        cachedState = state
        processor.reset()
        applyFixedState(state)
    }

    func unprepare() {
        processor.reset()
    }

    @inline(__always)
    func refreshSettingsRealtime() {
        if let fresh = box.tryReadFixedState() {
            cachedState = fresh
            applyFixedState(fresh)
        }
    }

    @inline(__always)
    private func applyFixedState(_ s: FixedAudioMixState) {
        processor.configureFixed(
            sampleRate: sampleRate,
            eqEnabled: s.eqEnabled,
            g0: s.g0, g1: s.g1, g2: s.g2, g3: s.g3, g4: s.g4, g5: s.g5,
            loudnessNormalization: s.loudnessNormalization,
            loudnessDb: s.hasLoudnessDb ? s.loudnessDb : nil,
            monoAudio: s.monoAudio,
            stereoBalance: s.stereoBalance
        )
    }
}

// MARK: - MTAudioProcessingTap C Callbacks

private let audioTapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let audioTapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<AudioTapContext>.fromOpaque(storage).release()
}

private let audioTapPrepare: MTAudioProcessingTapPrepareCallback = { tap, _, processingFormat in
    let storage = MTAudioProcessingTapGetStorage(tap)
    let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
    context.prepare(format: processingFormat.pointee)
}

private let audioTapUnprepare: MTAudioProcessingTapUnprepareCallback = { tap in
    let storage = MTAudioProcessingTapGetStorage(tap)
    let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
    context.unprepare()
}

private let audioTapProcess: MTAudioProcessingTapProcessCallback = { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
    var timeRange = CMTimeRange.zero
    let status = MTAudioProcessingTapGetSourceAudio(
        tap,
        numberFrames,
        bufferListInOut,
        flagsOut,
        &timeRange,
        numberFramesOut
    )
    guard status == noErr else { return }

    let frameCount = Int(numberFramesOut.pointee)
    guard frameCount > 0 else { return }

    let storage = MTAudioProcessingTapGetStorage(tap)
    let context = Unmanaged<AudioTapContext>.fromOpaque(storage).takeUnretainedValue()
    guard context.isFloat else { return }

    context.refreshSettingsRealtime()
    guard !context.processor.isBypassed else { return }

    let abl = UnsafeMutableAudioBufferListPointer(bufferListInOut)
    guard !abl.isEmpty else { return }

    let floatSize = MemoryLayout<Float>.size
    if context.isNonInterleaved {
        if abl.count >= 2,
           let lRaw = abl[0].mData,
           let rRaw = abl[1].mData {
            let maxL = Int(abl[0].mDataByteSize) / floatSize
            let maxR = Int(abl[1].mDataByteSize) / floatSize
            let safeFrames = min(frameCount, min(maxL, maxR))
            guard safeFrames > 0 else { return }
            context.processor.processStereoNonInterleaved(
                left: lRaw.assumingMemoryBound(to: Float.self),
                right: rRaw.assumingMemoryBound(to: Float.self),
                frameCount: safeFrames
            )
        } else if let mRaw = abl[0].mData {
            let maxFrames = Int(abl[0].mDataByteSize) / floatSize
            let safeFrames = min(frameCount, maxFrames)
            guard safeFrames > 0 else { return }
            context.processor.processMono(
                mRaw.assumingMemoryBound(to: Float.self),
                frameCount: safeFrames
            )
        }
    } else if let raw = abl[0].mData {
        let channels = max(1, Int(abl[0].mNumberChannels))
        let maxFrames = Int(abl[0].mDataByteSize) / (floatSize * channels)
        let safeFrames = min(frameCount, maxFrames)
        guard safeFrames > 0 else { return }
        let ptr = raw.assumingMemoryBound(to: Float.self)
        if channels == 2 {
            context.processor.processStereoInterleaved(ptr, frameCount: safeFrames)
        } else if channels == 1 {
            context.processor.processMono(ptr, frameCount: safeFrames)
        }
    }
}

// MARK: - AudioMixProcessor

/// Builds real-time `AVAudioMix` processing taps and applies pitch-preserved playback speed to `AVPlayer`.
enum AudioMixProcessor {
    /// Builds an `AVMutableAudioMix` with an `MTAudioProcessingTap` attached to the first audio track of `asset`.
    /// Returns `nil` gracefully if the asset has no audio track (e.g., HLS streams that do not expose PCM tracks).
    @MainActor
    static func makeAudioMix(for asset: AVAsset, settings: LiveAudioDSPBox) async -> AVAudioMix? {
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let audioTrack = tracks.first else {
            return nil
        }

        let context = AudioTapContext(box: settings)
        let retained = Unmanaged.passRetained(context)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retained.toOpaque(),
            init: audioTapInit,
            finalize: audioTapFinalize,
            prepare: audioTapPrepare,
            unprepare: audioTapUnprepare,
            process: audioTapProcess
        )

        var tapOut: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tapOut
        )
        guard status == noErr, let tap = tapOut else {
            retained.release()
            return nil
        }

        let params = AVMutableAudioMixInputParameters(track: audioTrack)
        params.audioTapProcessor = tap

        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }

    /// Applies playback speed (`0.5×...2.0×`) with high-quality `.spectral` pitch preservation.
    @MainActor
    static func applyPlaybackSpeed(_ speed: Double, to player: AVPlayer, item: AVPlayerItem?) {
        let clamped = Float(min(2.0, max(0.5, speed)))
        item?.audioTimePitchAlgorithm = .spectral
        player.currentItem?.audioTimePitchAlgorithm = .spectral
        player.defaultRate = clamped
        if player.rate != 0 {
            player.rate = clamped
        }
    }
}
#endif
