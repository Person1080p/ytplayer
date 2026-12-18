import Foundation
import Testing
import YTPCore
@testable import YTPPlayback

@Suite struct AudioEffectsTests {

    // MARK: - Helpers

    /// Generates a sine wave at `frequency` Hz with given `amplitude` and `sampleRate`.
    private func makeSine(frequency: Double, sampleRate: Double = 44_100, count: Int = 8_192, amplitude: Float = 0.25) -> [Float] {
        (0..<count).map { i in
            amplitude * Float(sin(2.0 * Double.pi * frequency * Double(i) / sampleRate))
        }
    }

    /// Computes RMS energy of the second half of a signal (after biquad filter transient settles).
    private func steadyRMS(_ samples: [Float]) -> Double {
        let start = samples.count / 2
        var sumSq = 0.0
        for i in start..<samples.count {
            let v = Double(samples[i])
            sumSq += v * v
        }
        return sqrt(sumSq / Double(samples.count - start))
    }

    // MARK: - Equalizer / BiquadFilter

    @Test func flatEQProducesUnityGain() {
        let input = makeSine(frequency: 910, amplitude: 0.4)
        var left = input
        var right = input

        var processor = AudioDSPProcessor(
            sampleRate: 44_100,
            settings: AudioDSPSettings(
                eqEnabled: true,
                eqBands: EQPreset.flat.defaultBands,
                loudnessNormalization: false
            )
        )
        #expect(processor.isBypassed)
        processor.processStereo(left: &left, right: &right)

        for i in 0..<input.count {
            #expect(abs(left[i] - input[i]) < 1e-6)
            #expect(abs(right[i] - input[i]) < 1e-6)
        }

        // Single peaking filter at 0 dB must also be exact unity.
        var unity = BiquadFilter.peaking(sampleRate: 44_100, frequency: 60, gainDb: 0)
        for sample in input.prefix(256) {
            #expect(abs(unity.processSample(sample) - sample) < 1e-6)
        }
    }

    @Test func bassBoostIncreases60HzRelativeTo7500Hz() {
        let lowIn = makeSine(frequency: 60, amplitude: 0.2)
        let highIn = makeSine(frequency: 7_500, amplitude: 0.2)

        let settings = AudioDSPSettings(
            eqEnabled: true,
            eqBands: [10.0, 0, 0, 0, 0, 0],
            loudnessNormalization: false
        )

        var lowProc = AudioDSPProcessor(sampleRate: 44_100, settings: settings)
        var lowL = lowIn
        var lowR = lowIn
        lowProc.processStereo(left: &lowL, right: &lowR)

        var highProc = AudioDSPProcessor(sampleRate: 44_100, settings: settings)
        var highL = highIn
        var highR = highIn
        highProc.processStereo(left: &highL, right: &highR)

        let lowGainRatio = steadyRMS(lowL) / steadyRMS(lowIn)
        let highGainRatio = steadyRMS(highL) / steadyRMS(highIn)

        // +10 dB ≈ 3.16× linear amplitude at 60 Hz; 7.5 kHz should remain near 1.0×.
        #expect(lowGainRatio > 2.8 && lowGainRatio < 3.5)
        #expect(abs(highGainRatio - 1.0) < 0.05)
        #expect(lowGainRatio > highGainRatio * 2.5)
    }

    @Test func bassBoostPresetEnhancesLowEndOverHighEnd() {
        let lowIn = makeSine(frequency: 60, amplitude: 0.2)
        let highIn = makeSine(frequency: 7_500, amplitude: 0.2)

        let settings = AudioDSPSettings(
            eqEnabled: true,
            eqBands: EQPreset.bassBoost.defaultBands,
            loudnessNormalization: false
        )

        var lowProc = AudioDSPProcessor(sampleRate: 44_100, settings: settings)
        var lowOut = lowIn
        lowProc.processMono(&lowOut)

        var highProc = AudioDSPProcessor(sampleRate: 44_100, settings: settings)
        var highOut = highIn
        highProc.processMono(&highOut)

        let lowGain = steadyRMS(lowOut) / steadyRMS(lowIn)
        let highGain = steadyRMS(highOut) / steadyRMS(highIn)
        #expect(lowGain > 1.75)
        #expect(lowGain > highGain * 1.6)
    }

    @Test func midCutAttenuatesCenterFrequency() {
        let midIn = makeSine(frequency: 910, amplitude: 0.3)
        var midOut = midIn
        var proc = AudioDSPProcessor(
            sampleRate: 44_100,
            settings: AudioDSPSettings(
                eqEnabled: true,
                eqBands: [0, 0, -12.0, 0, 0, 0],
                loudnessNormalization: false
            )
        )
        proc.processMono(&midOut)

        let ratio = steadyRMS(midOut) / steadyRMS(midIn)
        // -12 dB ≈ 0.251× amplitude.
        #expect(ratio > 0.22 && ratio < 0.29)
    }

    @Test func interleavedAndNonInterleavedStereoMatch() {
        let lIn = makeSine(frequency: 230, count: 1024, amplitude: 0.25)
        let rIn = makeSine(frequency: 3_600, count: 1024, amplitude: 0.25)

        let settings = AudioDSPSettings(
            eqEnabled: true,
            eqBands: EQPreset.electronic.defaultBands,
            loudnessNormalization: true,
            loudnessDb: -3.0,
            monoAudio: false,
            stereoBalance: -0.25
        )

        var nonInterleaved = AudioDSPProcessor(sampleRate: 44_100, settings: settings)
        var lOut = lIn
        var rOut = rIn
        nonInterleaved.processStereo(left: &lOut, right: &rOut)

        var interleaved = AudioDSPProcessor(sampleRate: 44_100, settings: settings)
        var mix = [Float](repeating: 0, count: lIn.count * 2)
        for i in 0..<lIn.count {
            mix[i * 2] = lIn[i]
            mix[i * 2 + 1] = rIn[i]
        }
        mix.withUnsafeMutableBufferPointer { buf in
            interleaved.processStereoInterleaved(buf.baseAddress!, frameCount: lIn.count)
        }

        for i in 0..<lIn.count {
            #expect(abs(mix[i * 2] - lOut[i]) < 1e-6)
            #expect(abs(mix[i * 2 + 1] - rOut[i]) < 1e-6)
        }
    }

    // MARK: - Loudness Normalization & Soft Limiter

    @Test func loudnessNormalizerGainMathAndClamping() {
        #expect(LoudnessNormalizer.linearGain(loudnessDb: nil) == 1.0)
        #expect(abs(LoudnessNormalizer.linearGain(loudnessDb: 0.0) - 1.0) < 1e-6)

        // +6 dB loud track → attenuate to ~0.501
        let loudGain = LoudnessNormalizer.linearGain(loudnessDb: 6.0)
        #expect(abs(loudGain - Float(pow(10.0, -6.0 / 20.0))) < 1e-4)

        // -6 dB quiet track → boost to ~1.995
        let quietGain = LoudnessNormalizer.linearGain(loudnessDb: -6.0)
        #expect(abs(quietGain - Float(pow(10.0, 6.0 / 20.0))) < 1e-4)

        // Clamped extremes
        #expect(abs(LoudnessNormalizer.linearGain(loudnessDb: 30.0) - Float(LoudnessNormalizer.minGain)) < 1e-6)
        #expect(abs(LoudnessNormalizer.linearGain(loudnessDb: -30.0) - Float(LoudnessNormalizer.maxGain)) < 1e-6)
    }

    @Test func softLimiterPreservesLinearRegionAndPreventsClipping() {
        // Below 0.95: exact passthrough
        for x: Float in [-0.95, -0.5, 0.0, 0.42, 0.94, 0.95] {
            #expect(LoudnessNormalizer.softLimit(x) == x)
        }

        // Above 0.95: smoothly compressed in the knee and bounded within [-1, 1]
        let s1 = LoudnessNormalizer.softLimit(0.98)
        let s2 = LoudnessNormalizer.softLimit(1.05)
        let s3 = LoudnessNormalizer.softLimit(1.5)
        let s4 = LoudnessNormalizer.softLimit(4.0)
        #expect(s1 > 0.95 && s1 < 0.98)
        #expect(s2 > s1 && s2 < 1.0)
        #expect(s3 >= s2 && s3 <= 1.0)
        #expect(s4 >= s3 && s4 <= 1.0)

        // Symmetric for negative peaks
        #expect(abs(LoudnessNormalizer.softLimit(-1.05) + s2) < 1e-6)

        // Boosted quiet track with hot transient never exceeds ±1.0
        var proc = AudioDSPProcessor(
            sampleRate: 44_100,
            settings: AudioDSPSettings(
                eqEnabled: false,
                loudnessNormalization: true,
                loudnessDb: -10.0
            )
        )
        var samples: [Float] = [0.8, -0.9, 0.95, -1.0]
        proc.processMono(&samples)
        for s in samples {
            #expect(abs(s) <= 1.0)
        }
    }

    // MARK: - Mono Downmix & Stereo Balance

    @Test func monoDownmixAveragesLeftAndRight() {
        var proc = AudioDSPProcessor(
            sampleRate: 44_100,
            settings: AudioDSPSettings(
                eqEnabled: false,
                loudnessNormalization: false,
                monoAudio: true,
                stereoBalance: 0.0
            )
        )
        var left: [Float] = [1.0, 0.8, -0.6, 0.4]
        var right: [Float] = [0.0, -0.8, -0.2, 0.4]
        proc.processStereo(left: &left, right: &right)

        let expected: [Float] = [0.5, 0.0, -0.4, 0.4]
        for i in 0..<expected.count {
            #expect(abs(left[i] - expected[i]) < 1e-6)
            #expect(abs(right[i] - expected[i]) < 1e-6)
        }
    }

    @Test func stereoBalancePansLeftCenterAndRight() {
        // Full left (-1.0)
        var leftOnly = AudioDSPProcessor(
            sampleRate: 44_100,
            settings: AudioDSPSettings(loudnessNormalization: false, stereoBalance: -1.0)
        )
        var l1: [Float] = [0.8, -0.4]
        var r1: [Float] = [0.6, 0.5]
        leftOnly.processStereo(left: &l1, right: &r1)
        #expect(abs(l1[0] - 0.8) < 1e-6 && abs(r1[0]) < 1e-6)
        #expect(abs(l1[1] - (-0.4)) < 1e-6 && abs(r1[1]) < 1e-6)

        // Full right (+1.0)
        var rightOnly = AudioDSPProcessor(
            sampleRate: 44_100,
            settings: AudioDSPSettings(loudnessNormalization: false, stereoBalance: 1.0)
        )
        var l2: [Float] = [0.8, -0.4]
        var r2: [Float] = [0.6, 0.5]
        rightOnly.processStereo(left: &l2, right: &r2)
        #expect(abs(l2[0]) < 1e-6 && abs(r2[0] - 0.6) < 1e-6)
        #expect(abs(l2[1]) < 1e-6 && abs(r2[1] - 0.5) < 1e-6)

        // Half left (-0.5)
        var halfLeft = AudioDSPProcessor(
            sampleRate: 44_100,
            settings: AudioDSPSettings(loudnessNormalization: false, stereoBalance: -0.5)
        )
        var l3: [Float] = [0.8]
        var r3: [Float] = [0.8]
        halfLeft.processStereo(left: &l3, right: &r3)
        #expect(abs(l3[0] - 0.8) < 1e-6)
        #expect(abs(r3[0] - 0.4) < 1e-6)
    }

    // MARK: - SleepTimerState

    @Test func sleepTimerCountdownFadeAndExpiration() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var timer = SleepTimerState()

        // Initially off
        #expect(!timer.isActive)
        #expect(timer.remainingSeconds(now: t0) == nil)
        #expect(timer.formattedRemaining(now: t0) == nil)
        #expect(!timer.shouldPauseOnTick(now: t0))
        #expect(!timer.shouldPauseAtTrackEnd())
        #expect(timer.fadeVolume(now: t0) == 1.0)

        // Start 15-minute countdown
        timer.start(minutes: 15, now: t0)
        #expect(timer.isActive)
        #expect(timer.remainingSeconds(now: t0) == 900)
        #expect(timer.formattedRemaining(now: t0) == "15:00")
        #expect(timer.fadeVolume(now: t0) == 1.0)

        // Mid-countdown formatting
        #expect(timer.formattedRemaining(now: t0.addingTimeInterval(90)) == "13:30")

        // Fade-out curve over final 10 seconds
        let at10sLeft = t0.addingTimeInterval(890)
        let at7sLeft = t0.addingTimeInterval(893)
        let at5sLeft = t0.addingTimeInterval(895)
        let at2sLeft = t0.addingTimeInterval(898)
        let atEnd = t0.addingTimeInterval(900)

        let v10 = timer.fadeVolume(now: at10sLeft)
        let v7 = timer.fadeVolume(now: at7sLeft)
        let v5 = timer.fadeVolume(now: at5sLeft)
        let v2 = timer.fadeVolume(now: at2sLeft)
        let v0 = timer.fadeVolume(now: atEnd)

        #expect(v10 == 1.0)
        #expect(v7 < 1.0 && v7 > v5)
        #expect(abs(v5 - 0.5) < 0.01)
        #expect(v2 < v5 && v2 > 0.0)
        #expect(v0 == 0.0)

        #expect(!timer.shouldPauseOnTick(now: at2sLeft))
        #expect(timer.shouldPauseOnTick(now: atEnd))

        // Extend by 5 minutes from 2 seconds left
        timer.extend(minutes: 5, now: at2sLeft)
        #expect(timer.remainingSeconds(now: at2sLeft) == 302)
        #expect(timer.fadeVolume(now: at2sLeft) == 1.0)

        // Consume expiration
        let afterExtended = at2sLeft.addingTimeInterval(302)
        let expired = timer.consumeTickExpiration(now: afterExtended)
        #expect(expired)
        #expect(timer.mode == .off)
        #expect(!timer.isActive)
    }

    @Test func sleepTimerLongDurationFormattingAndEndOfTrack() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var timer = SleepTimerState()

        timer.start(minutes: 90, now: t0)
        #expect(timer.formattedRemaining(now: t0) == "1:30:00")

        timer.setEndOfTrack()
        #expect(timer.isActive)
        #expect(timer.mode == .endOfTrack)
        #expect(timer.remainingSeconds(now: t0) == nil)
        #expect(timer.formattedRemaining(now: t0) == "End of track")
        #expect(!timer.shouldPauseOnTick(now: t0))
        #expect(timer.shouldPauseAtTrackEnd())
        #expect(timer.fadeVolume(now: t0) == 1.0)

        let consumedFirst = timer.consumeTrackEnd()
        #expect(consumedFirst)
        #expect(timer.mode == .off)
        let consumedSecond = timer.consumeTrackEnd()
        #expect(!consumedSecond)

        timer.setEndOfTrack()
        timer.cancel()
        #expect(timer.mode == .off)
    }
}
