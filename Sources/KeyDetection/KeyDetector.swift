import Foundation
import AVFoundation
import Accelerate

/// Musical key detection via chromagram analysis: FFT frames are folded into a
/// 12-bin pitch-class profile, then correlated against the Krumhansl-Kessler
/// major/minor key profiles across all 24 rotations. The best correlation wins;
/// confidence is how far it leads the runner-up.
enum KeyDetector {
    struct Result: Equatable {
        let tonic: Int      // 0 = C … 11 = B
        let isMajor: Bool
        let confidence: Double

        var name: String { KeyDetector.keyName(tonic: tonic, isMajor: isMajor) }
    }

    static let noteNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

    /// Compact form for badges: "Am", "F♯".
    static func shortName(tonic: Int, isMajor: Bool) -> String {
        let index = ((tonic % 12) + 12) % 12
        return noteNames[index] + (isMajor ? "" : "m")
    }

    static func keyName(tonic: Int, isMajor: Bool) -> String {
        let index = ((tonic % 12) + 12) % 12
        return "\(noteNames[index]) \(isMajor ? "Major" : "Minor")"
    }

    /// Key after a varispeed rate change: semitone shift plus leftover cents.
    static func shifted(tonic: Int, isMajor: Bool, rate: Double) -> (name: String, cents: Int) {
        let semitones = 12 * log2(max(rate, 0.01))
        let rounded = Int(semitones.rounded())
        let cents = Int(((semitones - Double(rounded)) * 100).rounded())
        let newTonic = ((tonic + rounded) % 12 + 12) % 12
        return (keyName(tonic: newTonic, isMajor: isMajor), cents)
    }

    static func detect(url: URL) async -> Result? {
        await Task.detached(priority: .userInitiated) {
            compute(url: url)
        }.value
    }

    private static func compute(url: URL) -> Result? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        // First 90 seconds is plenty for a stable profile.
        let frames = min(Int(file.length), Int(sampleRate * 90))
        guard frames > 16_384,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              (try? file.read(into: buffer, frameCount: AVAudioFrameCount(frames))) != nil,
              let data = buffer.floatChannelData else { return nil }

        let count = Int(buffer.frameLength)
        let channels = Int(format.channelCount)
        var mono = [Float](repeating: 0, count: count)
        for ch in 0..<channels {
            vDSP_vadd(mono, 1, data[ch], 1, &mono, 1, vDSP_Length(count))
        }
        var scale = 1 / Float(channels)
        vDSP_vsmul(mono, 1, &scale, &mono, 1, vDSP_Length(count))

        // FFT: 8192 ≈ 5.4 Hz resolution at 44.1 kHz — separates semitones from ~C2 up.
        let fftSize = 8_192
        let hop = 4_096
        let log2n = vDSP_Length(log2(Double(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        var chroma = [Double](repeating: 0, count: 12)
        var windowed = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: fftSize / 2)
        var imag = [Float](repeating: 0, count: fftSize / 2)
        var magnitudes = [Float](repeating: 0, count: fftSize / 2)

        // Precompute bin → pitch class for 55 Hz…5 kHz.
        let binCount = fftSize / 2
        var binPitchClass = [Int](repeating: -1, count: binCount)
        for bin in 1..<binCount {
            let frequency = Double(bin) * sampleRate / Double(fftSize)
            guard frequency >= 55, frequency <= 5_000 else { continue }
            let midi = 69 + 12 * log2(frequency / 440)
            binPitchClass[bin] = ((Int(midi.rounded()) % 12) + 12) % 12
        }

        var offset = 0
        mono.withUnsafeBufferPointer { monoPtr in
            while offset + fftSize <= count {
                vDSP_vmul(monoPtr.baseAddress! + offset, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
                real.withUnsafeMutableBufferPointer { realPtr in
                    imag.withUnsafeMutableBufferPointer { imagPtr in
                        var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                        windowed.withUnsafeBufferPointer { windowedPtr in
                            windowedPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) {
                                vDSP_ctoz($0, 2, &split, 1, vDSP_Length(fftSize / 2))
                            }
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(fftSize / 2))
                    }
                }
                for bin in 1..<binCount where binPitchClass[bin] >= 0 {
                    // sqrt compresses dynamics so loud transients don't dominate.
                    chroma[binPitchClass[bin]] += Double(magnitudes[bin]).squareRoot()
                }
                offset += hop
            }
        }

        let total = chroma.reduce(0, +)
        guard total > 0 else { return nil }
        chroma = chroma.map { $0 / total }

        // Krumhansl-Kessler probe-tone profiles.
        let major: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minor: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

        func correlation(_ profile: [Double], tonic: Int) -> Double {
            var shifted = [Double](repeating: 0, count: 12)
            for i in 0..<12 { shifted[i] = chroma[(i + tonic) % 12] }
            let meanP = profile.reduce(0, +) / 12
            let meanC = shifted.reduce(0, +) / 12
            var num = 0.0, denP = 0.0, denC = 0.0
            for i in 0..<12 {
                let dp = profile[i] - meanP
                let dc = shifted[i] - meanC
                num += dp * dc
                denP += dp * dp
                denC += dc * dc
            }
            let den = (denP * denC).squareRoot()
            return den > 0 ? num / den : 0
        }

        var scores: [(tonic: Int, isMajor: Bool, score: Double)] = []
        for tonic in 0..<12 {
            scores.append((tonic, true, correlation(major, tonic: tonic)))
            scores.append((tonic, false, correlation(minor, tonic: tonic)))
        }
        scores.sort { $0.score > $1.score }
        guard let best = scores.first, best.score > 0.3 else { return nil }
        let runnerUp = scores.dropFirst().first?.score ?? 0
        let confidence = min(1, max(0, (best.score - runnerUp) * 4 + best.score * 0.5))
        return Result(tonic: best.tonic, isMajor: best.isMajor, confidence: confidence)
    }
}
