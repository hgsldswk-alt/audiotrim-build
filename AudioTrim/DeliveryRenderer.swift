import AVFoundation
import AudioToolbox
import Foundation

extension MediaIO {
    struct RenderPart: Sendable {
        let source: SourceAsset
        let url: URL
        let range: FrameRange

        func frames(at rate: Int) -> Int64 {
            Int64((Double(range.count) * Double(rate) / Double(source.rate)).rounded())
        }
    }

    struct RenderPlan: Sendable {
        let parts: [RenderPart]
        let rate: Int
        let channels: Int
        let gaps: [Int]
        let transitions: [Int]
        let frameLimit: Int64?

        init(parts: [RenderPart], rate: Int, channels: Int, gap: Double = 0, fade: Double = 0,
             groupLengths: [Int]? = nil, frameLimit: Int64? = nil) {
            self.frameLimit = frameLimit
            self.parts = parts
            self.rate = rate
            self.channels = channels
            let overlap = Int(fade * Double(rate))
            let spacing = overlap > 0 ? 0 : Int((gap * Double(rate)).rounded())
            let edges = groupLengths.map { sizes -> Set<Int> in
                var total = 0
                return Set(sizes.dropLast().map { size in total += size; return total - 1 })
            }
            let neighbors = Array(zip(parts, parts.dropFirst()))
            gaps = neighbors.indices.map { edges?.contains($0) == false ? 0 : spacing }
            transitions = neighbors.enumerated().map { index, pair in
                guard edges?.contains(index) != false else { return 0 }
                return min(overlap, Int(pair.0.frames(at: rate) / 2), Int(pair.1.frames(at: rate) / 2))
            }
        }

        var frames: Int64 {
            let full = parts.reduce(0) { $0 + $1.frames(at: rate) } + Int64(gaps.reduce(0, +) - transitions.reduce(0, +))
            return min(full, frameLimit ?? full)
        }
        var seconds: Double { Double(frames) / Double(rate) }
    }

    static func encoderAvailable(_ format: ExportFormat) -> Bool {
        if format == .wav || format == .aiff || format == .m4a || format == .m4r { return true }
        var bytes: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_EncodeFormatIDs, 0, nil, &bytes) == noErr,
              bytes > 0 else { return false }
        var codecs = [AudioFormatID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioFormatID>.size)
        let status = codecs.withUnsafeMutableBytes {
            AudioFormatGetProperty(kAudioFormatProperty_EncodeFormatIDs, 0, nil, &bytes, $0.baseAddress!)
        }
        guard status == noErr, codecs.contains(format.audioCodec) else { return false }
        bytes = 0
        guard AudioFileGetGlobalInfoSize(kAudioFileGlobalInfo_WritableTypes, 0, nil, &bytes) == noErr,
              bytes > 0 else { return false }
        var containers = [AudioFileTypeID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioFileTypeID>.size)
        let result = containers.withUnsafeMutableBytes {
            AudioFileGetGlobalInfo(kAudioFileGlobalInfo_WritableTypes, 0, nil, &bytes, $0.baseAddress!)
        }
        return result == noErr && containers.contains(format.audioContainer)
    }

    static func render(_ plan: RenderPlan, format: ExportFormat, delivery: DeliveryOptions,
                       sound: SoundOptions, to url: URL, gainOffset: Int64 = 0, gainTotal: Int64? = nil,
                       progress: MediaProgress.Report = { _ in }) throws {
        guard plan.frames > 0, (1...2).contains(plan.channels),
              let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(plan.rate),
                                      channels: AVAudioChannelCount(plan.channels), interleaved: true)
        else { throw ClipFailure.data }
        guard encoderAvailable(format) else { throw ClipFailure.encoder }
        let file = try DeliveryFile(url: url, pcm: pcm, format: format, options: delivery, seconds: plan.seconds)
        let channels = plan.channels
        let total = plan.frames
        let envelope = sound.envelope(total: gainTotal ?? total, rate: plan.rate)
        var written: Int64 = 0

        func emit(_ samples: [Int16]) throws {
            let length = min(Int(total - written), samples.count / channels)
            guard length > 0 else { return }
            try Task.checkCancellation()
            guard let buffer = pcmBuffer(pcm, frames: length),
                  let data = buffer.int16ChannelData?[0] else { throw ClipFailure.export }
            for frame in 0..<Int(buffer.frameLength) {
                let gain = envelope(gainOffset + written + Int64(frame))
                for channel in 0..<channels {
                    let index = frame * channels + channel
                    data[index] = Int16(clamping: Int((Float(samples[index]) * gain).rounded()))
                }
            }
            try file.write(buffer)
            written += Int64(buffer.frameLength)
            progress(.init(stage: .export, fraction: min(0.99, Double(written) / Double(total))))
        }

        var tail: [Int16] = []
        for (index, part) in plan.parts.enumerated() {
            try Task.checkCancellation()
            guard written < total else { break }
            if index > 0 && plan.gaps[index - 1] > 0 {
                try emit([Int16](repeating: 0, count: plan.gaps[index - 1] * channels))
                if written == total { break }
            }
            let nextOverlap = index < plan.transitions.count ? plan.transitions[index] : 0
            let length = part.frames(at: plan.rate)
            let keepFrom = length - Int64(nextOverlap)
            var position: Int64 = 0
            var headIndex = 0
            let previousTail = tail
            tail.removeAll(keepingCapacity: true)
            try stream(part, to: pcm, frames: length) { block in
                guard let data = block.int16ChannelData?[0] else { throw ClipFailure.export }
                var ready: [Int16] = []
                ready.reserveCapacity(Int(block.frameLength) * channels)
                for frame in 0..<Int(block.frameLength) {
                    let absolute = position + Int64(frame)
                    for channel in 0..<channels {
                        let value = data[frame * channels + channel]
                        if headIndex < previousTail.count {
                            let ratio = Double(headIndex / channels + 1) / Double(previousTail.count / channels + 1)
                            let mixed = Double(previousTail[headIndex]) * (1 - ratio) + Double(value) * ratio
                            ready.append(Int16(clamping: Int(mixed.rounded())))
                            headIndex += 1
                        } else if absolute >= keepFrom {
                            tail.append(value)
                        } else {
                            ready.append(value)
                        }
                    }
                }
                position += Int64(block.frameLength)
                try emit(ready)
                return written < total
            }
        }
        guard written == total else { throw ClipFailure.export }
        try file.finish()
    }

    private static func stream(_ part: RenderPart, to target: AVAudioFormat, frames: Int64,
                               emit: (AVAudioPCMBuffer) throws -> Bool) throws {
        let file = try AVAudioFile(forReading: part.url, commonFormat: .pcmFormatInt16, interleaved: true)
        guard part.range.start >= 0, part.range.end <= file.length, part.range.count > 0 else {
            throw ClipFailure.damaged
        }
        file.framePosition = part.range.start
        let matching = file.processingFormat.sampleRate == target.sampleRate
            && file.processingFormat.channelCount == target.channelCount
        if matching {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192)
            else { throw ClipFailure.export }
            while file.framePosition < part.range.end {
                try Task.checkCancellation()
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, part.range.end - file.framePosition)))
                guard buffer.frameLength > 0 else { throw ClipFailure.damaged }
                if try !emit(buffer) { return }
            }
            return
        }
        guard let converter = AVAudioConverter(from: file.processingFormat, to: target),
              let buffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else {
            throw ClipFailure.encoder
        }
        converter.primeMethod = .none
        converter.downmix = file.processingFormat.channelCount > target.channelCount
        var remaining = frames
        while remaining > 0 {
            try Task.checkCancellation()
            buffer.frameLength = 0
            var readError: Error?
            var convertError: NSError?
            let status = converter.convert(to: buffer, error: &convertError) { count, state in
                let available = part.range.end - file.framePosition
                guard available > 0 else { state.pointee = .endOfStream; return nil }
                let count = AVAudioFrameCount(min(Int64(count), available, 32768))
                guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
                    readError = ClipFailure.export
                    state.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: count)
                    guard input.frameLength > 0 else { throw ClipFailure.damaged }
                    state.pointee = .haveData
                    return input
                } catch {
                    readError = error
                    state.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if status == .error { throw convertError ?? ClipFailure.export }
            if buffer.frameLength == 0 {
                guard status == .endOfStream, remaining <= 1,
                      let silence = pcmBuffer(target, frames: Int(remaining)),
                      let data = silence.int16ChannelData?[0] else { throw ClipFailure.export }
                for channel in 0..<Int(target.channelCount) { data[channel] = 0 }
                _ = try emit(silence)
                return
            }
            buffer.frameLength = AVAudioFrameCount(min(Int64(buffer.frameLength), remaining))
            if try !emit(buffer) { return }
            remaining -= Int64(buffer.frameLength)
        }
    }
}

extension ExportFormat {
    var audioCodec: AudioFormatID {
        switch self {
        case .wav, .aiff: return kAudioFormatLinearPCM
        case .m4a, .m4r, .aac: return kAudioFormatMPEG4AAC
        case .mp3: return kAudioFormatMPEGLayer3
        case .ac3: return kAudioFormatAC3
        case .flac: return kAudioFormatFLAC
        }
    }

    fileprivate var audioContainer: AudioFileTypeID {
        switch self {
        case .wav: return kAudioFileWAVEType
        case .aiff: return kAudioFileAIFFType
        case .m4a, .m4r: return kAudioFileM4AType
        case .aac: return kAudioFileAAC_ADTSType
        case .mp3: return kAudioFileMP3Type
        case .ac3: return kAudioFileAC3Type
        case .flac: return kAudioFileFLACType
        }
    }
}

private final class DeliveryFile {
    private var file: ExtAudioFileRef?

    init(url: URL, pcm: AVAudioFormat, format: ExportFormat, options: DeliveryOptions, seconds: Double) throws {
        var client = pcm.streamDescription.pointee
        var output = client
        switch format {
        case .wav: break
        case .aiff: output.mFormatFlags |= kAudioFormatFlagIsBigEndian
        default:
            output = AudioStreamBasicDescription(mSampleRate: pcm.sampleRate, mFormatID: format.audioCodec,
                mFormatFlags: format == .flac ? kAppleLosslessFormatFlag_16BitSourceData : 0,
                mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
                mChannelsPerFrame: pcm.channelCount, mBitsPerChannel: 0, mReserved: 0)
            var count = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &count, &output))
        }
        var created: ExtAudioFileRef?
        try Self.check(ExtAudioFileCreateWithURL(url as CFURL, format.audioContainer, &output, nil, 0, &created))
        guard let created else { throw ClipFailure.encoder }
        do {
            try Self.check(ExtAudioFileSetProperty(created, kExtAudioFileProperty_ClientDataFormat,
                                                  UInt32(MemoryLayout.size(ofValue: client)), &client))
            if !format.isLossless {
                var converter: AudioConverterRef?
                var size = UInt32(MemoryLayout.size(ofValue: converter))
                try Self.check(ExtAudioFileGetProperty(created, kExtAudioFileProperty_AudioConverter, &size, &converter))
                guard let converter else { throw ClipFailure.encoder }
                if format == .mp3 {
                    var strategy = options.mode == .vbr ? kAudioCodecBitRateControlMode_Variable : kAudioCodecBitRateControlMode_Constant
                    try Self.check(AudioConverterSetProperty(converter, kAudioCodecPropertyBitRateControlMode,
                                                            UInt32(MemoryLayout.size(ofValue: strategy)), &strategy))
                }
                if format == .mp3 && options.mode == .vbr {
                    let target = options.bitRate(channels: Int(pcm.channelCount), seconds: seconds, format: format)
                    var quality = UInt32(min(127, max(0, (target - 32) * 127 / 288)))
                    try Self.check(AudioConverterSetProperty(converter, kAudioCodecPropertySoundQualityForVBR,
                                                            UInt32(MemoryLayout.size(ofValue: quality)), &quality))
                } else {
                    var bits = UInt32(options.bitRate(channels: Int(pcm.channelCount), seconds: seconds, format: format) * 1000)
                    try Self.check(AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate,
                                                            UInt32(MemoryLayout.size(ofValue: bits)), &bits))
                }
                var config: CFArray?
                try Self.check(ExtAudioFileSetProperty(created, kExtAudioFileProperty_ConverterConfig,
                                                      UInt32(MemoryLayout.size(ofValue: config)), &config))
            }
        } catch {
            ExtAudioFileDispose(created)
            throw error
        }
        file = created
    }

    func write(_ buffer: AVAudioPCMBuffer) throws {
        guard let file else { throw ClipFailure.export }
        try Self.check(ExtAudioFileWrite(file, buffer.frameLength, buffer.audioBufferList))
    }

    func finish() throws {
        guard let file else { return }
        self.file = nil
        try Self.check(ExtAudioFileDispose(file))
    }

    deinit { if let file { ExtAudioFileDispose(file) } }

    private static func check(_ status: OSStatus) throws {
        guard status != noErr else { return }
        if status == -34 { throw ClipFailure.storage }
        throw ClipFailure.encoder
    }
}
