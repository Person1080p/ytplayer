import Foundation
import YTPCore

/// Standard RBJ Audio EQ Cookbook peaking biquad filter using Direct Form II Transposed.
/// Designed for zero-allocation real-time audio processing on both Linux and iOS.
public struct BiquadFilter: Equatable, Hashable, Sendable {
    public var b0: Double
    public var b1: Double
    public var b2: Double
    public var a1: Double
    public var a2: Double

    private var z1: Double = 0
    private var z2: Double = 0

    public static let unity = BiquadFilter(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    public init(b0: Double = 1, b1: Double = 0, b2: Double = 0, a1: Double = 0, a2: Double = 0) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    /// Creates a peaking EQ biquad filter for the given sample rate, center frequency (Hz), gain (dB), and Q factor.
    public static func peaking(sampleRate: Double, frequency: Double, gainDb: Double, q: Double = 1.2) -> BiquadFilter {
        var filter = BiquadFilter.unity
        filter.updatePeaking(sampleRate: sampleRate, frequency: frequency, gainDb: gainDb, q: q)
        return filter
    }

    /// Updates peaking EQ coefficients in place without clearing filter delay state (avoids clicks during live adjustment).
    public mutating func updatePeaking(sampleRate: Double, frequency: Double, gainDb: Double, q: Double = 1.2) {
        let clampedGain = min(12.0, max(-12.0, gainDb))
        guard sampleRate > 0, frequency > 0, q > 0, abs(clampedGain) >= 1e-4 else {
            b0 = 1
            b1 = 0
            b2 = 0
            a1 = 0
            a2 = 0
            return
        }

        // Clamp center frequency safely below Nyquist to keep the biquad stable.
        let safeFreq = min(frequency, sampleRate * 0.45)
        let a = pow(10.0, clampedGain / 40.0)
        let omega = (2.0 * Double.pi * safeFreq) / sampleRate
        let cosOmega = cos(omega)
        let sinOmega = sin(omega)
        let alpha = sinOmega / (2.0 * q)

        let rawB0 = 1.0 + alpha * a
        let rawB1 = -2.0 * cosOmega
        let rawB2 = 1.0 - alpha * a
        let rawA0 = 1.0 + alpha / a
        let rawA1 = -2.0 * cosOmega
        let rawA2 = 1.0 - alpha / a

        let invA0 = 1.0 / rawA0
        b0 = rawB0 * invA0
        b1 = rawB1 * invA0
        b2 = rawB2 * invA0
        a1 = rawA1 * invA0
        a2 = rawA2 * invA0
    }

    @inline(__always)
    public mutating func processSample(_ input: Double) -> Double {
        let output = b0 * input + z1
        z1 = b1 * input - a1 * output + z2
        z2 = b2 * input - a2 * output
        return output
    }

    @inline(__always)
    public mutating func processSample(_ input: Float) -> Float {
        Float(processSample(Double(input)))
    }

    /// Clears internal filter delay memory.
    public mutating func reset() {
        z1 = 0
        z2 = 0
    }
}

/// ReplayGain / Sound Check loudness normalization relative to YouTube's -14 LUFS target,
/// paired with a smooth `tanh` soft limiter above 0.95 to prevent clipping on boosted quiet tracks.
public enum LoudnessNormalizer {
    public static let minGain: Double = 0.25
    public static let maxGain: Double = 2.5
    public static let softLimitThreshold: Float = 0.95

    /// Computes linear gain from YouTube's `playerConfig.audioConfig.loudnessDb` (dB relative to -14 LUFS).
    /// Positive `loudnessDb` means the track is louder than target and is attenuated; negative is boosted.
    public static func linearGain(loudnessDb: Double?) -> Float {
        guard let db = loudnessDb, db.isFinite else { return 1.0 }
        let raw = pow(10.0, -db / 20.0)
        let clamped = min(maxGain, max(minGain, raw))
        return Float(clamped)
    }

    /// Smooth C¹ soft limiter: exact unity for `|x| <= 0.95`, smooth `tanh` saturation approaching `±1.0` above `0.95`.
    @inline(__always)
    public static func softLimit(_ sample: Float) -> Float {
        let threshold = softLimitThreshold
        let absVal = abs(sample)
        guard absVal > threshold else { return sample }
        let headroom: Float = 1.0 - threshold
        let excess = absVal - threshold
        let limited = threshold + headroom * Float(tanh(Double(excess / headroom)))
        return sample >= 0 ? limited : -limited
    }
}

/// Stereo balance helper for `balance` in `-1.0...1.0` (`-1` full left, `0` center, `+1` full right).
public enum StereoBalance {
    /// Returns linear `(left, right)` channel gains. Centered balance (`0.0`) yields exact unity `(1.0, 1.0)`.
    @inline(__always)
    public static func gains(for balance: Double) -> (left: Float, right: Float) {
        let clamped = min(1.0, max(-1.0, balance))
        let left: Float = clamped > 0 ? Float(1.0 - clamped) : 1.0
        let right: Float = clamped < 0 ? Float(1.0 + clamped) : 1.0
        return (left, right)
    }
}

/// Snapshot of real-time audio DSP settings (pure Foundation, `Sendable`).
public struct AudioDSPSettings: Equatable, Hashable, Sendable {
    public var eqEnabled: Bool
    public var eqBands: [Double]
    public var loudnessNormalization: Bool
    public var loudnessDb: Double?
    public var monoAudio: Bool
    public var stereoBalance: Double

    public init(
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

    public init(device: DevicePrefs, loudnessDb: Double? = nil) {
        self.init(
            eqEnabled: device.eqEnabled,
            eqBands: device.eqBands,
            loudnessNormalization: device.loudnessNormalization,
            loudnessDb: loudnessDb,
            monoAudio: device.monoAudio,
            stereoBalance: device.stereoBalance
        )
    }

    /// True when no DSP stage modifies the audio signal, allowing O(1) bypass on the render thread.
    public var isBypassed: Bool {
        let hasActiveEQ = eqEnabled && eqBands.contains { abs($0) >= 1e-4 }
        let hasActiveNorm = loudnessNormalization && (loudnessDb.map { abs($0) >= 1e-4 } ?? false)
        let hasBalance = abs(stereoBalance) >= 1e-4
        return !hasActiveEQ && !hasActiveNorm && !monoAudio && !hasBalance
    }
}

/// Fixed-storage 6-band EQ + loudness normalization + mono downmix + stereo balance DSP processor.
/// Allocates no heap memory during `configureFixed` or any `process*` call, making it safe for real-time audio threads.
public struct AudioDSPProcessor: Sendable {
    public static let bandCount = 6
    public static let defaultQ: Double = 1.2

    public private(set) var sampleRate: Double
    private var leftFilters: (BiquadFilter, BiquadFilter, BiquadFilter, BiquadFilter, BiquadFilter, BiquadFilter)
    private var rightFilters: (BiquadFilter, BiquadFilter, BiquadFilter, BiquadFilter, BiquadFilter, BiquadFilter)
    private var bandGains: (Double, Double, Double, Double, Double, Double)

    private var eqActive: Bool = false
    private var needsLimiter: Bool = false
    private var loudnessGain: Float = 1.0
    private var monoAudio: Bool = false
    private var balanceLeft: Float = 1.0
    private var balanceRight: Float = 1.0
    private var bypassed: Bool = true

    public init(sampleRate: Double = 44_100, settings: AudioDSPSettings = AudioDSPSettings()) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 44_100
        self.leftFilters = (.unity, .unity, .unity, .unity, .unity, .unity)
        self.rightFilters = (.unity, .unity, .unity, .unity, .unity, .unity)
        self.bandGains = (0, 0, 0, 0, 0, 0)
        configure(sampleRate: self.sampleRate, settings: settings)
    }

    /// Configures all DSP parameters from an `AudioDSPSettings` value.
    public mutating func configure(sampleRate: Double, settings: AudioDSPSettings) {
        let b = settings.eqBands
        let g0 = b.count > 0 ? b[0] : 0
        let g1 = b.count > 1 ? b[1] : 0
        let g2 = b.count > 2 ? b[2] : 0
        let g3 = b.count > 3 ? b[3] : 0
        let g4 = b.count > 4 ? b[4] : 0
        let g5 = b.count > 5 ? b[5] : 0
        configureFixed(
            sampleRate: sampleRate,
            eqEnabled: settings.eqEnabled,
            g0: g0, g1: g1, g2: g2, g3: g3, g4: g4, g5: g5,
            loudnessNormalization: settings.loudnessNormalization,
            loudnessDb: settings.loudnessDb,
            monoAudio: settings.monoAudio,
            stereoBalance: settings.stereoBalance
        )
    }

    /// Zero-allocation parameter update suitable for the real-time audio render thread.
    public mutating func configureFixed(
        sampleRate: Double,
        eqEnabled: Bool,
        g0: Double, g1: Double, g2: Double, g3: Double, g4: Double, g5: Double,
        loudnessNormalization: Bool,
        loudnessDb: Double?,
        monoAudio: Bool,
        stereoBalance: Double
    ) {
        let rate = sampleRate > 0 ? sampleRate : 44_100
        let rateChanged = abs(rate - self.sampleRate) >= 1e-3
        if rateChanged {
            self.sampleRate = rate
        }

        let c0 = eqEnabled ? min(12.0, max(-12.0, g0)) : 0
        let c1 = eqEnabled ? min(12.0, max(-12.0, g1)) : 0
        let c2 = eqEnabled ? min(12.0, max(-12.0, g2)) : 0
        let c3 = eqEnabled ? min(12.0, max(-12.0, g3)) : 0
        let c4 = eqEnabled ? min(12.0, max(-12.0, g4)) : 0
        let c5 = eqEnabled ? min(12.0, max(-12.0, g5)) : 0

        let gainsChanged =
            abs(c0 - bandGains.0) >= 1e-4 ||
            abs(c1 - bandGains.1) >= 1e-4 ||
            abs(c2 - bandGains.2) >= 1e-4 ||
            abs(c3 - bandGains.3) >= 1e-4 ||
            abs(c4 - bandGains.4) >= 1e-4 ||
            abs(c5 - bandGains.5) >= 1e-4

        if rateChanged || gainsChanged {
            bandGains = (c0, c1, c2, c3, c4, c5)
            // EQPreset.frequencies: [60, 230, 910, 3600, 7500, 14000]
            leftFilters.0.updatePeaking(sampleRate: rate, frequency: 60, gainDb: c0, q: Self.defaultQ)
            leftFilters.1.updatePeaking(sampleRate: rate, frequency: 230, gainDb: c1, q: Self.defaultQ)
            leftFilters.2.updatePeaking(sampleRate: rate, frequency: 910, gainDb: c2, q: Self.defaultQ)
            leftFilters.3.updatePeaking(sampleRate: rate, frequency: 3600, gainDb: c3, q: Self.defaultQ)
            leftFilters.4.updatePeaking(sampleRate: rate, frequency: 7500, gainDb: c4, q: Self.defaultQ)
            leftFilters.5.updatePeaking(sampleRate: rate, frequency: 14000, gainDb: c5, q: Self.defaultQ)

            rightFilters.0.updatePeaking(sampleRate: rate, frequency: 60, gainDb: c0, q: Self.defaultQ)
            rightFilters.1.updatePeaking(sampleRate: rate, frequency: 230, gainDb: c1, q: Self.defaultQ)
            rightFilters.2.updatePeaking(sampleRate: rate, frequency: 910, gainDb: c2, q: Self.defaultQ)
            rightFilters.3.updatePeaking(sampleRate: rate, frequency: 3600, gainDb: c3, q: Self.defaultQ)
            rightFilters.4.updatePeaking(sampleRate: rate, frequency: 7500, gainDb: c4, q: Self.defaultQ)
            rightFilters.5.updatePeaking(sampleRate: rate, frequency: 14000, gainDb: c5, q: Self.defaultQ)
        }

        let anyEQ = eqEnabled && (
            abs(c0) >= 1e-4 || abs(c1) >= 1e-4 || abs(c2) >= 1e-4 ||
            abs(c3) >= 1e-4 || abs(c4) >= 1e-4 || abs(c5) >= 1e-4
        )
        let anyEQBoost = eqEnabled && (c0 > 1e-4 || c1 > 1e-4 || c2 > 1e-4 || c3 > 1e-4 || c4 > 1e-4 || c5 > 1e-4)

        self.eqActive = anyEQ
        self.loudnessGain = loudnessNormalization ? LoudnessNormalizer.linearGain(loudnessDb: loudnessDb) : 1.0
        self.monoAudio = monoAudio
        let balance = StereoBalance.gains(for: stereoBalance)
        self.balanceLeft = balance.left
        self.balanceRight = balance.right
        self.needsLimiter = anyEQBoost || self.loudnessGain > 1.0001
        self.bypassed = !anyEQ
            && abs(self.loudnessGain - 1.0) < 1e-4
            && !monoAudio
            && abs(balanceLeft - 1.0) < 1e-4
            && abs(balanceRight - 1.0) < 1e-4
    }

    /// Resets all biquad filter delay lines (call on seek / unprepare / track change).
    public mutating func reset() {
        leftFilters.0.reset(); leftFilters.1.reset(); leftFilters.2.reset()
        leftFilters.3.reset(); leftFilters.4.reset(); leftFilters.5.reset()
        rightFilters.0.reset(); rightFilters.1.reset(); rightFilters.2.reset()
        rightFilters.3.reset(); rightFilters.4.reset(); rightFilters.5.reset()
    }

    public var isBypassed: Bool { bypassed }

    /// Processes non-interleaved stereo Float32 PCM buffers in place.
    public mutating func processStereoNonInterleaved(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0, !bypassed else { return }

        let runEQ = eqActive
        let gain = loudnessGain
        let applyGain = abs(gain - 1.0) >= 1e-4
        let toMono = monoAudio
        let bL = balanceLeft
        let bR = balanceRight
        let applyBalance = abs(bL - 1.0) >= 1e-4 || abs(bR - 1.0) >= 1e-4
        let limit = needsLimiter

        for i in 0..<frameCount {
            var l = left[i]
            var r = right[i]

            if runEQ {
                l = processLeftEQ(l)
                r = processRightEQ(r)
            }
            if applyGain {
                l *= gain
                r *= gain
            }
            if toMono {
                let m: Float = 0.5 * (l + r)
                l = m
                r = m
            }
            if applyBalance {
                l *= bL
                r *= bR
            }
            if limit {
                l = LoudnessNormalizer.softLimit(l)
                r = LoudnessNormalizer.softLimit(r)
            }

            left[i] = l
            right[i] = r
        }
    }

    /// Processes interleaved stereo Float32 PCM buffer (`[L0, R0, L1, R1, ...]`) in place.
    public mutating func processStereoInterleaved(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0, !bypassed else { return }

        let runEQ = eqActive
        let gain = loudnessGain
        let applyGain = abs(gain - 1.0) >= 1e-4
        let toMono = monoAudio
        let bL = balanceLeft
        let bR = balanceRight
        let applyBalance = abs(bL - 1.0) >= 1e-4 || abs(bR - 1.0) >= 1e-4
        let limit = needsLimiter

        for i in 0..<frameCount {
            let idx = i * 2
            var l = buffer[idx]
            var r = buffer[idx + 1]

            if runEQ {
                l = processLeftEQ(l)
                r = processRightEQ(r)
            }
            if applyGain {
                l *= gain
                r *= gain
            }
            if toMono {
                let m: Float = 0.5 * (l + r)
                l = m
                r = m
            }
            if applyBalance {
                l *= bL
                r *= bR
            }
            if limit {
                l = LoudnessNormalizer.softLimit(l)
                r = LoudnessNormalizer.softLimit(r)
            }

            buffer[idx] = l
            buffer[idx + 1] = r
        }
    }

    /// Processes a mono Float32 PCM buffer in place (EQ + loudness normalization + soft limiter).
    public mutating func processMono(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0, !bypassed else { return }

        let runEQ = eqActive
        let gain = loudnessGain
        let applyGain = abs(gain - 1.0) >= 1e-4
        let limit = needsLimiter
        guard runEQ || applyGain || limit else { return }

        for i in 0..<frameCount {
            var s = buffer[i]
            if runEQ {
                s = processLeftEQ(s)
            }
            if applyGain {
                s *= gain
            }
            if limit {
                s = LoudnessNormalizer.softLimit(s)
            }
            buffer[i] = s
        }
    }

    /// Convenience array overload for stereo non-interleaved processing.
    public mutating func processStereo(left: inout [Float], right: inout [Float]) {
        let count = min(left.count, right.count)
        guard count > 0 else { return }
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                guard let lPtr = lBuf.baseAddress, let rPtr = rBuf.baseAddress else { return }
                processStereoNonInterleaved(left: lPtr, right: rPtr, frameCount: count)
            }
        }
    }

    /// Convenience array overload for mono processing.
    public mutating func processMono(_ samples: inout [Float]) {
        let count = samples.count
        guard count > 0 else { return }
        samples.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            processMono(ptr, frameCount: count)
        }
    }

    @inline(__always)
    private mutating func processLeftEQ(_ sample: Float) -> Float {
        var x = Double(sample)
        x = leftFilters.0.processSample(x)
        x = leftFilters.1.processSample(x)
        x = leftFilters.2.processSample(x)
        x = leftFilters.3.processSample(x)
        x = leftFilters.4.processSample(x)
        x = leftFilters.5.processSample(x)
        return Float(x)
    }

    @inline(__always)
    private mutating func processRightEQ(_ sample: Float) -> Float {
        var x = Double(sample)
        x = rightFilters.0.processSample(x)
        x = rightFilters.1.processSample(x)
        x = rightFilters.2.processSample(x)
        x = rightFilters.3.processSample(x)
        x = rightFilters.4.processSample(x)
        x = rightFilters.5.processSample(x)
        return Float(x)
    }
}
