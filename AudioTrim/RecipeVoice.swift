import AVFoundation
import Foundation

@MainActor
final class RecipeVoice {
    private let speaker = AVSpeechSynthesizer()
    private var writer: AVAudioFile?
    private var completion: CheckedContinuation<Bool, Never>?

    func render(to url: URL) async -> Bool {
        let text = Array(repeating: L.t("recipe.sampleScript"), count: 4).joined(separator: " ")
        let sample = AVSpeechUtterance(string: text)
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        let voiceLanguage = ["zh-Hans": "zh-CN", "zh-Hant": "zh-TW", "ja": "ja-JP"][language] ?? "en-US"
        sample.voice = AVSpeechSynthesisVoice(language: voiceLanguage)
        return await withCheckedContinuation { done in
            completion = done
            speaker.write(sample) { [weak self] buffer in
                guard let samples = buffer as? AVAudioPCMBuffer else { return }
                if samples.frameLength == 0 {
                    DispatchQueue.main.async { self?.finish(self?.writer != nil) }
                    return
                }
                guard let copy = AVAudioPCMBuffer(pcmFormat: samples.format, frameCapacity: samples.frameLength) else {
                    DispatchQueue.main.async { self?.finish(false) }
                    return
                }
                copy.frameLength = samples.frameLength
                let input = UnsafeMutableAudioBufferListPointer(samples.mutableAudioBufferList)
                let output = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
                for (source, target) in zip(input, output) {
                    if let from = source.mData, let to = target.mData {
                        memcpy(to, from, Int(source.mDataByteSize))
                    }
                }
                DispatchQueue.main.async { self?.consume(copy, at: url) }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard let self, self.completion != nil else { return }
                self.speaker.stopSpeaking(at: .immediate)
                self.finish(false)
            }
        }
    }

    private func consume(_ pcm: AVAudioPCMBuffer, at url: URL) {
        guard completion != nil else { return }
        do {
            if writer == nil {
                writer = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                         commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
            }
            try writer?.write(from: pcm)
        } catch { finish(false) }
    }

    private func finish(_ success: Bool) {
        writer = nil
        let callback = completion
        completion = nil
        callback?.resume(returning: success)
    }
}
