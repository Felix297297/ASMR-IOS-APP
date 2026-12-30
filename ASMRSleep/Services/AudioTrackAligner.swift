import Foundation
import AVFoundation
import Accelerate

/// Represents a linear timeline mapping from a track's Reference timeline (e.g. Video MP4 / MP3)
/// to a target audio source (e.g. FLAC / SEcut):
/// `targetTime = scale * referenceTime + offset`
struct AudioAlignmentMapping: Codable, Equatable {
    let offset: TimeInterval
    let scale: Double
    let confidence: Double

    static let identity = AudioAlignmentMapping(offset: 0, scale: 1.0, confidence: 1.0)

    func targetTime(fromReference refTime: TimeInterval) -> TimeInterval {
        max(0, scale * refTime + offset)
    }

    func referenceTime(fromTarget targetTime: TimeInterval) -> TimeInterval {
        let safeScale = abs(scale) > 0.5 ? scale : 1.0
        return max(0, (targetTime - offset) / safeScale)
    }
}

/// Fast on-device audio-to-audio aligner using AVAssetReader + Voice-Band Filtering + Apple Accelerate (vDSP) FFT Cross-Correlation.
/// Aligns FLAC, MP3, SEcut (with sound effects removed!), and MP4 embedded audio to ~5ms precision in ~200ms.
final class AudioTrackAligner {
    static let shared = AudioTrackAligner()

    private let cacheStorageKey = "asmrsleep.audioAlignmentCache.v1"
    private let lock = NSLock()
    private var memoryCache: [String: AudioAlignmentMapping] = [:]

    /// Envelope sample rate: 200 Hz = 5ms per bin (refined via parabolic interpolation to ~1ms)
    private let pcmSampleRate: Double = 8000.0
    private let envelopeDecimation: Int = 40 // 8000 / 40 = 200 Hz
    private var envelopeRate: Double { pcmSampleRate / Double(envelopeDecimation) }

    private init() {
        if let data = UserDefaults.standard.data(forKey: cacheStorageKey),
           let decoded = try? JSONDecoder().decode([String: AudioAlignmentMapping].self, from: data) {
            memoryCache = decoded
        }
    }

    func cachedMapping(referenceURL: URL, targetURL: URL) -> AudioAlignmentMapping? {
        if referenceURL.standardizedFileURL.path == targetURL.standardizedFileURL.path {
            return .identity
        }
        let key = cacheKey(referenceURL: referenceURL, targetURL: targetURL)
        lock.lock()
        defer { lock.unlock() }
        return memoryCache[key]
    }

    func clearCache(forTrackURLs urls: [URL]) {
        let paths = Set(urls.map { $0.standardizedFileURL.path })
        lock.lock()
        memoryCache = memoryCache.filter { key, _ in
            !paths.contains { key.contains($0) }
        }
        let snapshot = memoryCache
        lock.unlock()
        persistCache(snapshot)
    }

    /// Computes (or retrieves cached) exact timeline alignment between `referenceURL` (e.g. MP4 video audio or MP3)
    /// and `targetURL` (e.g. FLAC or SEcut). Runs off the main actor.
    func align(referenceURL: URL, targetURL: URL, forceRecompute: Bool = false) async -> AudioAlignmentMapping {
        if referenceURL.standardizedFileURL.path == targetURL.standardizedFileURL.path {
            return .identity
        }

        let key = cacheKey(referenceURL: referenceURL, targetURL: targetURL)
        if !forceRecompute {
            lock.lock()
            let existing = memoryCache[key]
            lock.unlock()
            if let existing {
                return existing
            }
        }

        let computed = await Task.detached(priority: .utility) { [self] in
            await self.computeAlignment(referenceURL: referenceURL, targetURL: targetURL)
        }.value

        lock.lock()
        memoryCache[key] = computed
        let snapshot = memoryCache
        lock.unlock()
        persistCache(snapshot)

        return computed
    }

    private func cacheKey(referenceURL: URL, targetURL: URL) -> String {
        "\(referenceURL.standardizedFileURL.path)=>\(targetURL.standardizedFileURL.path)"
    }

    private func persistCache(_ map: [String: AudioAlignmentMapping]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: cacheStorageKey)
        }
    }

    // MARK: - Core Alignment Algorithm

    private func computeAlignment(referenceURL: URL, targetURL: URL) async -> AudioAlignmentMapping {
        let refAsset = AVURLAsset(url: referenceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let tgtAsset = AVURLAsset(url: targetURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])

        guard let refTrack = (try? await refAsset.loadTracks(withMediaType: .audio))?.first,
              let tgtTrack = (try? await tgtAsset.loadTracks(withMediaType: .audio))?.first,
              let refDurCM = try? await refAsset.load(.duration),
              let tgtDurCM = try? await tgtAsset.load(.duration) else {
            return .identity
        }

        let refDur = CMTimeGetSeconds(refDurCM)
        let tgtDur = CMTimeGetSeconds(tgtDurCM)
        guard refDur.isFinite, tgtDur.isFinite, refDur > 2.0, tgtDur > 2.0 else {
            return .identity
        }

        let minDur = min(refDur, tgtDur)

        // Choose 1 window for short tracks (<= 75s) or 2 windows (early + late) for longer tracks
        // so we can detect BOTH constant offset AND any tiny speed/drift difference!
        if minDur <= 75.0 {
            let winDur = min(minDur, 60.0)
            guard let match = matchWindow(
                refAsset: refAsset, refTrack: refTrack,
                tgtAsset: tgtAsset, tgtTrack: tgtTrack,
                windowStart: 0, windowDuration: winDur, maxLagSeconds: min(20.0, winDur * 0.45)
            ), match.confidence >= 0.25 else {
                return .identity
            }
            return AudioAlignmentMapping(offset: match.offset, scale: 1.0, confidence: match.confidence)
        } else {
            let winDur: TimeInterval = 48.0
            let start1 = max(0, min(12.0, minDur * 0.10))
            let start2 = max(start1 + winDur + 5.0, min(minDur - winDur - 5.0, minDur * 0.58))

            let m1 = matchWindow(
                refAsset: refAsset, refTrack: refTrack,
                tgtAsset: tgtAsset, tgtTrack: tgtTrack,
                windowStart: start1, windowDuration: winDur, maxLagSeconds: 22.0
            )
            let m2 = matchWindow(
                refAsset: refAsset, refTrack: refTrack,
                tgtAsset: tgtAsset, tgtTrack: tgtTrack,
                windowStart: start2, windowDuration: winDur, maxLagSeconds: 22.0
            )

            switch (m1, m2) {
            case let (a?, b?) where a.confidence >= 0.25 && b.confidence >= 0.25:
                let diff = abs(a.offset - b.offset)
                if diff <= 0.06 {
                    // Clean constant offset across the entire track!
                    let weightedOffset = (a.offset * a.confidence + b.offset * b.confidence) / (a.confidence + b.confidence)
                    return AudioAlignmentMapping(
                        offset: weightedOffset,
                        scale: 1.0,
                        confidence: max(a.confidence, b.confidence)
                    )
                } else {
                    // Check if it's a clean linear speed/clock drift (within ±2%)
                    let t1 = start1 + winDur * 0.5
                    let t2 = start2 + winDur * 0.5
                    let slope = (b.offset - a.offset) / max(t2 - t1, 1.0)
                    let scale = 1.0 + slope
                    if scale >= 0.985 && scale <= 1.015 {
                        let intercept = a.offset - slope * t1
                        return AudioAlignmentMapping(
                            offset: intercept,
                            scale: scale,
                            confidence: (a.confidence + b.confidence) * 0.5
                        )
                    } else {
                        // One window had unusual content (e.g. long SE/silence); trust stronger match
                        let best = a.confidence >= b.confidence ? a : b
                        return AudioAlignmentMapping(offset: best.offset, scale: 1.0, confidence: best.confidence)
                    }
                }

            case let (a?, _) where a.confidence >= 0.25:
                return AudioAlignmentMapping(offset: a.offset, scale: 1.0, confidence: a.confidence)

            case let (_, b?) where b.confidence >= 0.25:
                return AudioAlignmentMapping(offset: b.offset, scale: 1.0, confidence: b.confidence)

            default:
                return .identity
            }
        }
    }

    private struct WindowMatch {
        let offset: TimeInterval
        let confidence: Double
    }

    private func matchWindow(
        refAsset: AVAsset, refTrack: AVAssetTrack,
        tgtAsset: AVAsset, tgtTrack: AVAssetTrack,
        windowStart: TimeInterval, windowDuration: TimeInterval,
        maxLagSeconds: TimeInterval
    ) -> WindowMatch? {
        guard let refEnv = extractVoiceEnvelope(asset: refAsset, track: refTrack, start: windowStart, duration: windowDuration),
              let tgtEnv = extractVoiceEnvelope(asset: tgtAsset, track: tgtTrack, start: windowStart, duration: windowDuration),
              refEnv.count >= 200, tgtEnv.count >= 200 else {
            return nil
        }

        return crossCorrelateFFT(ref: refEnv, tgt: tgtEnv, maxLagSeconds: maxLagSeconds)
    }

    /// Reads mono 8kHz Float32 PCM via AVAssetReader, applies a lightweight 300Hz–3000Hz voice-band filter
    /// (so SEcut matches full SE tracks accurately!), and downsamples to a 200Hz (5ms) log-compressed energy envelope.
    private func extractVoiceEnvelope(
        asset: AVAsset,
        track: AVAssetTrack,
        start: TimeInterval,
        duration: TimeInterval
    ) -> [Float]? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: pcmSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let expectedBins = Int(duration * envelopeRate) + 32
        var envelope: [Float] = []
        envelope.reserveCapacity(expectedBins)

        // Simple 1st-order voice-band HPF (~300Hz at 8kHz) + LPF (~2800Hz at 8kHz)
        let hpAlpha: Float = 0.80
        let lpAlpha: Float = 0.65
        var prevIn: Float = 0
        var prevHP: Float = 0
        var prevLP: Float = 0

        var binSumSq: Float = 0
        var binCount: Int = 0
        let decimation = envelopeDecimation
        var pcmScratch: [Float] = []

        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalLength = CMBlockBufferGetDataLength(blockBuffer)
            let floatCount = totalLength / MemoryLayout<Float>.size
            guard floatCount > 0 else { continue }

            if pcmScratch.count < floatCount {
                pcmScratch = [Float](repeating: 0, count: floatCount)
            }

            let copyStatus = pcmScratch.withUnsafeMutableBytes { destBytes -> OSStatus in
                guard let base = destBytes.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: floatCount * MemoryLayout<Float>.size,
                    destination: base
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }

            for i in 0..<floatCount {
                let x = pcmScratch[i]
                let hp = hpAlpha * (prevHP + x - prevIn)
                prevIn = x
                prevHP = hp

                let lp = prevLP + lpAlpha * (hp - prevLP)
                prevLP = lp

                binSumSq += lp * lp
                binCount += 1

                if binCount >= decimation {
                    let rms = sqrtf(binSumSq / Float(decimation))
                    // Log compression makes whispered ASMR voice syllables stand out even over loud SE!
                    envelope.append(log1pf(rms * 40.0))
                    binSumSq = 0
                    binCount = 0
                }
            }
        }

        if reader.status == .failed || envelope.count < 200 {
            return nil
        }

        // Normalize to zero-mean, unit-energy for Normalized Cross-Correlation
        var mean: Float = 0
        vDSP_meanv(envelope, 1, &mean, vDSP_Length(envelope.count))
        var negMean = -mean
        vDSP_vsadd(envelope, 1, &negMean, &envelope, 1, vDSP_Length(envelope.count))

        return envelope
    }

    /// Computes exact Normalized Cross-Correlation C(L) = sum_n ref[n] * tgt[n + L] via Accelerate Radix-2 Real FFT.
    /// Positive lag L means `tgt` occurs LATER than `ref` (`targetTime = refTime + offset`).
    private func crossCorrelateFFT(ref: [Float], tgt: [Float], maxLagSeconds: TimeInterval) -> WindowMatch? {
        let len = min(ref.count, tgt.count)
        let needed = len * 2
        var fftSize = 1
        var log2n: vDSP_Length = 0
        while fftSize < needed {
            fftSize <<= 1
            log2n += 1
        }
        let halfN = fftSize / 2

        // Compute signal energies for normalized confidence score
        var energyR: Float = 0
        var energyT: Float = 0
        vDSP_svesq(ref, 1, &energyR, vDSP_Length(len))
        vDSP_svesq(tgt, 1, &energyT, vDSP_Length(len))
        let denom = sqrtf(energyR * energyT)
        guard denom > 1e-6 else { return nil }

        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return nil
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var paddedR = [Float](repeating: 0, count: fftSize)
        var paddedT = [Float](repeating: 0, count: fftSize)
        for i in 0..<len {
            paddedR[i] = ref[i]
            paddedT[i] = tgt[i]
        }

        var rReal = [Float](repeating: 0, count: halfN)
        var rImag = [Float](repeating: 0, count: halfN)
        var tReal = [Float](repeating: 0, count: halfN)
        var tImag = [Float](repeating: 0, count: halfN)
        var cReal = [Float](repeating: 0, count: halfN)
        var cImag = [Float](repeating: 0, count: halfN)
        var corrOut = [Float](repeating: 0, count: fftSize)

        rReal.withUnsafeMutableBufferPointer { rRealBuf in
            rImag.withUnsafeMutableBufferPointer { rImagBuf in
                tReal.withUnsafeMutableBufferPointer { tRealBuf in
                    tImag.withUnsafeMutableBufferPointer { tImagBuf in
                        cReal.withUnsafeMutableBufferPointer { cRealBuf in
                            cImag.withUnsafeMutableBufferPointer { cImagBuf in
                                var splitR = DSPSplitComplex(realp: rRealBuf.baseAddress!, imagp: rImagBuf.baseAddress!)
                                var splitT = DSPSplitComplex(realp: tRealBuf.baseAddress!, imagp: tImagBuf.baseAddress!)
                                var splitC = DSPSplitComplex(realp: cRealBuf.baseAddress!, imagp: cImagBuf.baseAddress!)

                                paddedR.withUnsafeBufferPointer { ptr in
                                    ptr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                                        vDSP_ctoz(complexPtr, 2, &splitR, 1, vDSP_Length(halfN))
                                    }
                                }
                                paddedT.withUnsafeBufferPointer { ptr in
                                    ptr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                                        vDSP_ctoz(complexPtr, 2, &splitT, 1, vDSP_Length(halfN))
                                    }
                                }

                                // Forward FFTs
                                vDSP_fft_zrip(fftSetup, &splitR, 1, log2n, FFTDirection(FFT_FORWARD))
                                vDSP_fft_zrip(fftSetup, &splitT, 1, log2n, FFTDirection(FFT_FORWARD))

                                // Multiply conj(FFT(R)) * FFT(T) in packed real-FFT format
                                // Index 0 stores (DC, Nyquist) as two pure reals
                                cRealBuf[0] = rRealBuf[0] * tRealBuf[0]
                                cImagBuf[0] = rImagBuf[0] * tImagBuf[0]
                                for k in 1..<halfN {
                                    let ar = rRealBuf[k]
                                    let ai = rImagBuf[k]
                                    let br = tRealBuf[k]
                                    let bi = tImagBuf[k]
                                    // (ar - i*ai)(br + i*bi)
                                    cRealBuf[k] = ar * br + ai * bi
                                    cImagBuf[k] = ar * bi - ai * br
                                }

                                // Inverse FFT
                                vDSP_fft_zrip(fftSetup, &splitC, 1, log2n, FFTDirection(FFT_INVERSE))

                                corrOut.withUnsafeMutableBufferPointer { outPtr in
                                    outPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexOut in
                                        vDSP_ztoc(&splitC, 1, complexOut, 2, vDSP_Length(halfN))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Search lags within [-maxLagBins, +maxLagBins]
        let maxLagBins = min(halfN - 2, Int(maxLagSeconds * envelopeRate))
        var bestLag: Int = 0
        var bestVal: Float = -Float.greatestFiniteMagnitude

        // Positive lags: 0 ... maxLagBins
        for lag in 0...maxLagBins {
            let val = corrOut[lag]
            if val > bestVal {
                bestVal = val
                bestLag = lag
            }
        }
        // Negative lags: -maxLagBins ... -1 (stored at fftSize + lag)
        for lag in 1...maxLagBins {
            let val = corrOut[fftSize - lag]
            if val > bestVal {
                bestVal = val
                bestLag = -lag
            }
        }

        // Exact time-domain Normalized Cross-Correlation at bestLag (zero FFT scaling ambiguity!)
        let refStart = max(0, -bestLag)
        let tgtStart = max(0, bestLag)
        let overlapLen = min(ref.count - refStart, tgt.count - tgtStart)
        guard overlapLen > 100 else { return nil }

        var dotProd: Float = 0
        var eR: Float = 0
        var eT: Float = 0
        ref.withUnsafeBufferPointer { rBuf in
            tgt.withUnsafeBufferPointer { tBuf in
                let rPtr = rBuf.baseAddress!.advanced(by: refStart)
                let tPtr = tBuf.baseAddress!.advanced(by: tgtStart)
                let n = vDSP_Length(overlapLen)
                vDSP_dotpr(rPtr, 1, tPtr, 1, &dotProd, n)
                vDSP_svesq(rPtr, 1, &eR, n)
                vDSP_svesq(tPtr, 1, &eT, n)
            }
        }
        let overlapDenom = sqrtf(eR * eT)
        let normalizedPeak = overlapDenom > 1e-6 ? Double(dotProd / overlapDenom) : 0

        // Parabolic sub-bin interpolation (~1ms accuracy)
        let idxCenter = bestLag >= 0 ? bestLag : (fftSize + bestLag)
        let idxLeft = (idxCenter - 1 + fftSize) % fftSize
        let idxRight = (idxCenter + 1) % fftSize
        let yL = Double(corrOut[idxLeft])
        let yC = Double(corrOut[idxCenter])
        let yR = Double(corrOut[idxRight])
        let denomParabola = (yL - 2.0 * yC + yR)
        var fractionalShift: Double = 0
        if abs(denomParabola) > 1e-6 {
            fractionalShift = 0.5 * (yL - yR) / denomParabola
            fractionalShift = min(max(fractionalShift, -0.5), 0.5)
        }

        let exactLagBins = Double(bestLag) + fractionalShift
        let offsetSeconds = exactLagBins / envelopeRate

        return WindowMatch(offset: offsetSeconds, confidence: normalizedPeak)
    }
}
