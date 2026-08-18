# KeyDetection

Musical key detection for Swift, on-device, with no dependencies beyond
Accelerate.

Give it an audio file, get back the key and a confidence score.

```swift
import KeyDetection

if let result = await KeyDetector.detect(url: fileURL) {
    print(result.name)                              // "F♯ Minor"
    print(KeyDetector.shortName(tonic: result.tonic,
                                isMajor: result.isMajor))  // "F♯m"
    print(result.confidence)                        // 0.0 ... 1.0
}
```

## How it works

1. **Mono downmix** of the first 90 seconds, which is plenty for a stable
   profile and keeps analysis fast on a phone.
2. **STFT** at 8192 samples with 50% overlap and a Hann window. At 44.1 kHz
   that's roughly 5.4 Hz resolution, enough to separate semitones from about
   C2 upward.
3. **Chromagram**: every bin between 55 Hz and 5 kHz is mapped to one of twelve
   pitch classes and accumulated. Magnitudes are square-rooted first so loud
   transients don't dominate the profile.
4. **Krumhansl-Kessler correlation**: the normalised 12-bin profile is rotated
   through all twelve tonics and correlated against the major and minor
   probe-tone profiles. Best of the 24 wins.
5. **Confidence** is derived from how far the winner leads the runner-up, so a
   track that sits ambiguously between relative major and minor reports low
   confidence rather than a confident coin-flip.

Analysis runs on a detached task; `detect(url:)` is `async`.

## Varispeed

If you pitch a track up or down, the key moves with it:

```swift
let (name, cents) = KeyDetector.shifted(tonic: result.tonic,
                                        isMajor: result.isMajor,
                                        rate: 1.06)
// ("G Minor", -1)  ← nearest key, plus the leftover cents
```

Useful for DJ tooling, where a 6% tempo nudge lands you between semitones.

## Limitations

- **Whole-file analysis.** A track that modulates gets one answer, confidently.
  Windowed detection would be the fix.
- **Returns `nil`** below a 0.3 correlation floor rather than guessing. Sparse
  or heavily percussive material often has no meaningful key, and saying so is
  more useful than naming one.
- **Equal temperament** is assumed throughout.

## Install

```swift
.package(url: "https://github.com/kylel1213/swift-key-detection", from: "1.0.0")
```

Requires iOS 16 / macOS 13.

## Origin

Extracted from [SampleShot](https://sampleshot.studio), a sampling and
production app for iPhone and Mac.

MIT licensed.
