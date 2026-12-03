import Foundation

struct SoundOptions: Codable, Equatable, Hashable, Sendable {
    var volume = 1.0
    var fadeIn = 0.0
    var fadeOut = 0.0

    func gain(at frame: Int64, total: Int64, rate: Int) -> Float {
        envelope(total: total, rate: rate)(frame)
    }

    func envelope(total: Int64, rate: Int) -> (Int64) -> Float {
        let first = ExportFade.frames(seconds: fadeIn, rate: rate, total: total)
        let last = ExportFade.frames(seconds: fadeOut, rate: rate, total: total)
        return { frame in
            let head = first == 0 ? 1 : min(1, Double(frame) / Double(first))
            let tail = last == 0 ? 1 : min(1, Double(total - 1 - frame) / Double(last))
            return Float(volume * max(0, min(head, tail)))
        }
    }
}

enum BitRateMode: String, CaseIterable, Codable, Sendable { case cbr, vbr }

struct DeliveryOptions: Codable, Equatable, Hashable, Sendable {
    var rate = 0
    var channels = 0
    var kilobits = 0
    var mode = BitRateMode.cbr
    var targetBytes: Int64 = 0
    var targetSeconds = 0.0
    var wholeTrack = false

    func ringtoneFrames(rate: Int) -> Int64? {
        guard targetSeconds > 0 && targetSeconds <= ExportFormat.ringtoneSeconds else { return nil }
        return Int64((targetSeconds * Double(rate)).rounded(.down))
    }

    static let rates = [0, 44100, 48000]
    static let bitRates = [0, 64, 96, 128, 160, 192, 224, 256, 320]
    var valid: Bool {
        Self.rates.contains(rate) && (0...2).contains(channels) && Self.bitRates.contains(kilobits)
            && (0...10_000_000_000).contains(targetBytes) && (0...86_400).contains(targetSeconds)
    }

    func rate(for source: Int, format: ExportFormat) -> Int {
        if format == .ac3 { return 48000 }
        return rate == 0 ? source : rate
    }

    func channelCount(_ source: Int) -> Int { channels == 0 ? source : channels }

    func bitRate(channels: Int, seconds: Double, format: ExportFormat) -> Int {
        let baseline = kilobits == 0 ? (channels == 1 ? 96 : 128) : kilobits
        let ceiling = format == .mp3 || format == .ac3 ? 320 : (channels == 1 ? 160 : 256)
        var result = min(ceiling, baseline)
        if targetBytes > 0 && seconds > 0 {
            let budget = (Double(targetBytes) - 4096) * 0.008 / seconds
            let usable = Double(result) > budget ? Self.bitRates.last { $0 > 0 && Double($0) <= budget } ?? 32 : result
            result = min(result, usable)
        }
        return result
    }

    func estimatedBytes(format: ExportFormat, rate: Int, channels: Int, seconds: Double) -> Int64 {
        let bytesPerSecond = format.isLossless ? Double(rate * channels * 2)
            : Double(bitRate(channels: channels, seconds: seconds, format: format) * 125)
        return Int64(ceil(seconds * bytesPerSecond)) + 4096
    }

    func issue(bytes: Int64, seconds: Double, format: ExportFormat) -> ClipFailure? {
        if targetBytes > 0 && bytes > targetBytes { return .targetSize }
        let limit = format == .m4r ? (targetSeconds > 0 ? min(30, targetSeconds) : 30) : targetSeconds
        if limit > 0 && seconds > limit + (format == .m4r ? 0.03 : 0.001) { return .targetDuration }
        return nil
    }
}

extension ExportFormat {
    var isLossless: Bool { self == .wav || self == .aiff || self == .flac }
}

extension ExportRecord {
    var deliveryIssue: ClipFailure? {
        (spec.delivery ?? DeliveryOptions()).issue(bytes: bytes, seconds: seconds, format: spec.format)
    }
}

extension FrameRange {
    func excluding(from source: SourceAsset) -> [FrameRange]? {
        guard isValid(total: source.frames, rate: source.rate) else { return nil }
        let ranges = [FrameRange(start: 0, end: start), FrameRange(start: end, end: source.frames)]
            .filter { $0.count > 0 }
        let total = ranges.reduce(0) { $0 + $1.count }
        return total >= Self.minimum(total: source.frames, rate: source.rate) ? ranges : nil
    }

    func nudged(startEdge: Bool, direction: Int64, source: SourceAsset) -> Self {
        let step = direction * Int64(source.rate) / 4
        return startEdge ? movingStart(start + step, total: source.frames, rate: source.rate)
                         : movingEnd(end + step, total: source.frames, rate: source.rate)
    }
}

enum RecipeKind: String, Codable, Sendable { case trim, delivery }

struct RelativeTrim: Codable, Equatable, Hashable, Sendable {
    var head = 0.0
    var tail = 0.0
    var percent = false

    var valid: Bool {
        let limit = percent ? 100.0 : 86_400
        return (0..<limit).contains(head) && (0..<limit).contains(tail)
            && (head > 0 || tail > 0) && (!percent || head + tail < 100)
    }

    func range(in source: SourceAsset) -> FrameRange? {
        guard valid else { return nil }
        let multiplier = percent ? Double(source.frames) / 100 : Double(source.rate)
        let range = FrameRange(start: Int64((head * multiplier).rounded()),
                               end: source.frames - Int64((tail * multiplier).rounded()))
        return range.isValid(total: source.frames, rate: source.rate) ? range : nil
    }
}

struct Recipe: Codable, Equatable, Hashable, Sendable {
    static let maxBytes = 1024
    static let fileExtension = "atrrecipe"
    static let typeIdentifier = "com.hgsldswk.audiotrim.recipe"
    static let linkPrefix = "audiotrim://recipe/"
    private(set) var version = 1
    var name: String
    var kind: RecipeKind
    var trim: RelativeTrim? = nil
    var format: ExportFormat? = nil
    var delivery: DeliveryOptions? = nil

    init(name: String, kind: RecipeKind, trim: RelativeTrim? = nil, format: ExportFormat? = nil,
         delivery: DeliveryOptions? = nil) {
        self.name = name
        self.kind = kind
        self.trim = trim
        self.format = format
        self.delivery = delivery
    }

    func checked() throws -> Self {
        guard version == 1 else { throw ClipFailure.presetVersion }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 40,
              name.utf8.count <= 160, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ClipFailure.badCode }
        switch kind {
        case .trim:
            guard trim?.valid == true, format == nil, delivery == nil else { throw ClipFailure.badCode }
        case .delivery:
            guard trim == nil, let format, let delivery, delivery.valid,
                  format == .mp3 || delivery.mode == .cbr,
                  format != .m4r || (delivery.targetSeconds > 0 && delivery.targetSeconds <= 30)
            else { throw ClipFailure.badCode }
        }
        return self
    }

    func encoded() throws -> Data {
        let data = try JSONEncoder().encode(checked())
        guard data.count <= Self.maxBytes else { throw ClipFailure.badCode }
        return data
    }

    func token() throws -> String {
        let recipe = try checked()
        var bytes: [UInt8] = []
        if let trim = recipe.trim {
            bytes.append(trim.percent ? 1 : 0)
            Self.append(trim.head.bitPattern, to: &bytes)
            Self.append(trim.tail.bitPattern, to: &bytes)
        } else if let format = recipe.format, let delivery = recipe.delivery,
                  let codec = Self.tokenFormats.firstIndex(of: format),
                  let sample = DeliveryOptions.rates.firstIndex(of: delivery.rate),
                  let bitrate = DeliveryOptions.bitRates.firstIndex(of: delivery.kilobits) {
            bytes += [2, UInt8(codec), UInt8(sample), UInt8(delivery.channels), UInt8(bitrate),
                      (delivery.mode == .vbr ? 1 : 0) | (delivery.wholeTrack ? 2 : 0)]
            Self.append(UInt64(delivery.targetBytes), to: &bytes)
            Self.append(delivery.targetSeconds.bitPattern, to: &bytes)
        } else { throw ClipFailure.badCode }
        bytes.append(contentsOf: recipe.name.utf8)
        return "AT1:" + Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static let tokenFormats: [ExportFormat] = [.m4a, .wav, .m4r, .mp3, .aac, .flac, .ac3, .aiff]

    private static func append(_ word: UInt64, to bytes: inout [UInt8]) {
        for byte in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: word >> (byte * 8))) }
    }

    private static func decodeToken(_ data: Data) throws -> Self {
        if data.first == 123 { return try decode(data) }
        let bytes = Array(data)
        guard let category = bytes.first else { throw ClipFailure.badCode }
        func word(at offset: Int) -> UInt64 {
            (0..<8).reduce(0) { $0 | (UInt64(bytes[offset + $1]) << ($1 * 8)) }
        }
        func name(at offset: Int) throws -> String {
            guard let name = String(bytes: bytes.dropFirst(offset), encoding: .utf8) else { throw ClipFailure.badCode }
            return name
        }
        switch category {
        case 0, 1:
            guard bytes.count > 17 else { throw ClipFailure.badCode }
            return try Self(name: name(at: 17), kind: .trim,
                            trim: RelativeTrim(head: Double(bitPattern: word(at: 1)), tail: Double(bitPattern: word(at: 9)),
                                               percent: category == 1)).checked()
        case 2:
            guard bytes.count > 22, tokenFormats.indices.contains(Int(bytes[1])),
                  DeliveryOptions.rates.indices.contains(Int(bytes[2])),
                  DeliveryOptions.bitRates.indices.contains(Int(bytes[4])), bytes[5] <= 3,
                  word(at: 6) <= UInt64(Int64.max) else { throw ClipFailure.badCode }
            let delivery = DeliveryOptions(rate: DeliveryOptions.rates[Int(bytes[2])], channels: Int(bytes[3]),
                kilobits: DeliveryOptions.bitRates[Int(bytes[4])], mode: bytes[5] & 1 == 1 ? .vbr : .cbr,
                targetBytes: Int64(word(at: 6)), targetSeconds: Double(bitPattern: word(at: 14)), wholeTrack: bytes[5] & 2 == 2)
            return try Self(name: name(at: 22), kind: .delivery, format: tokenFormats[Int(bytes[1])], delivery: delivery).checked()
        default:
            throw ClipFailure.presetVersion
        }
    }

    func link() throws -> URL {
        guard let url = URL(string: Self.linkPrefix + String((try token()).dropFirst(4)))
        else { throw ClipFailure.badCode }
        return url
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes, !data.isEmpty else { throw ClipFailure.badCode }
        do {
            struct Header: Decodable { let version: Int }
            guard try JSONDecoder().decode(Header.self, from: data).version == 1 else { throw ClipFailure.presetVersion }
            return try JSONDecoder().decode(Self.self, from: data).checked()
        } catch let issue as ClipFailure { throw issue }
        catch { throw ClipFailure.badCode }
    }

    static func decode(text: String) throws -> Self {
        guard text.utf8.count <= maxBytes * 4 else { throw ClipFailure.badCode }
        let lines = text.split(whereSeparator: \.isNewline)
        guard let line = lines.lazy.map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("AT1:") || $0.lowercased().hasPrefix(linkPrefix) })
        else { throw ClipFailure.badCode }
        let fragment = line.dropFirst(line.hasPrefix("AT1:") ? 4 : linkPrefix.count)
        guard fragment.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw ClipFailure.badCode }
        var base64 = fragment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { throw ClipFailure.badCode }
        return try decodeToken(data)
    }
}

struct SavedRecipe: Identifiable, Codable, Sendable {
    var id = UUID()
    var recipe: Recipe
}
