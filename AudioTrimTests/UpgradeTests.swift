import AVFoundation
import XCTest

final class UpgradeTests: XCTestCase {
    private func source(rate: Int = 48000, frames: Int64 = 2_400_000) -> SourceAsset {
        SourceAsset(id: UUID(), originalName: "Interview.wav", storedName: "original.wav",
                    kind: .audio, hash: UUID().uuidString, trackIndex: 0,
                    rate: rate, channels: 1, frames: frames, bytes: frames * 2)
    }

    func testMiddleRemovalAndNudgePreserveSourceCoordinates() throws {
        let audio = source()
        let middle = FrameRange(start: 480_000, end: 1_440_000)
        XCTAssertEqual(middle.excluding(from: audio), [
            FrameRange(start: 0, end: 480_000), FrameRange(start: 1_440_000, end: audio.frames)
        ])
        XCTAssertNil(audio.audioFrames.excluding(from: audio))
        XCTAssertEqual(audio.audioFrames.nudged(startEdge: true, direction: -1, source: audio), audio.audioFrames)
        XCTAssertEqual(middle.nudged(startEdge: false, direction: 1, source: audio).end, 1_452_000)
        XCTAssertEqual(middle.nudged(startEdge: true, direction: -1, source: audio).start, 468_000)
    }

    func testRecipeFileTextAndURLRoundTripAndValidate() throws {
        let audio = source()
        let recipe = Recipe(name: "Podcast intro", kind: .trim, trim: RelativeTrim(head: 10, tail: 20, percent: true))
        XCTAssertEqual(try Recipe.decode(recipe.encoded()), recipe)
        XCTAssertEqual(try Recipe.decode(text: "A preset\n" + recipe.token() + "\n#QuickAudioTrim"), recipe)
        XCTAssertEqual(try Recipe.decode(text: recipe.link().absoluteString), recipe)
        XCTAssertLessThan(try recipe.token().count, 60)
        let ringtone = Recipe(name: "30s ringtone", kind: .delivery, format: .m4r,
                              delivery: DeliveryOptions(rate: 44100, channels: 1, targetBytes: 1_000_000,
                                                        targetSeconds: 30, wholeTrack: true))
        XCTAssertEqual(try Recipe.decode(text: ringtone.token()), ringtone)
        XCTAssertLessThan(try ringtone.token().count, 60)
        XCTAssertEqual(recipe.trim?.range(in: audio), FrameRange(start: 240_000, end: 1_920_000))
        XCTAssertNil(RelativeTrim(head: 30).range(in: source(frames: 100)))
        XCTAssertThrowsError(try Recipe.decode(Data(repeating: 0, count: Recipe.maxBytes + 1)))
        XCTAssertThrowsError(try Recipe.decode(Data(#"{"version":2,"kind":"unknown"}"#.utf8))) {
            XCTAssertEqual($0 as? ClipFailure, .presetVersion)
        }
        XCTAssertThrowsError(try Recipe(name: "Bad", kind: .trim, trim: RelativeTrim(head: 70, tail: 30, percent: true)).encoded())
        XCTAssertThrowsError(try Recipe(name: "Bad", kind: .delivery, format: .m4r,
                                        delivery: DeliveryOptions(targetSeconds: 31)).encoded())
        XCTAssertThrowsError(try Recipe(name: "Bad", kind: .delivery, format: .wav,
                                        delivery: DeliveryOptions(mode: .vbr)).encoded())
    }

    func testRecipeImportIsAppendOnlyAcrossReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let library = MediaLibrary(root: root, cache: cache)
        _ = try await library.open()
        let original = Recipe(name: "Intro", kind: .trim, trim: RelativeTrim(head: 2))
        let incoming = Recipe(name: "Intro", kind: .trim, trim: RelativeTrim(head: 4))
        let first = try await library.addRecipe(original)
        let file = root.appendingPathComponent("Incoming.atrrecipe")
        try incoming.encoded().write(to: file)
        let decoded = try await library.readRecipe(file)
        let second = try await library.addRecipe(decoded)
        XCTAssertNotEqual(first.id, second.id)
        let reopened = try await MediaLibrary(root: root, cache: cache).open()
        XCTAssertEqual(reopened.presets?.map(\.recipe), [original, incoming])
    }

    func testDeliveryTargetsAndIndependentSoundEnvelope() {
        let options = DeliveryOptions(rate: 44100, channels: 1, kilobits: 160,
                                      targetBytes: 850_000, targetSeconds: 90)
        XCTAssertEqual(options.bitRate(channels: 1, seconds: 100, format: .m4a), 64)
        XCTAssertEqual(options.estimatedBytes(format: .wav, rate: 44100, channels: 1, seconds: 1), 92_296)
        XCTAssertEqual(options.issue(bytes: 851_001, seconds: 88, format: .m4a), .targetSize)
        XCTAssertEqual(options.issue(bytes: 850_000, seconds: 90.1, format: .m4a), .targetDuration)
        XCTAssertNil(options.issue(bytes: 850_000, seconds: 90, format: .m4a))
        XCTAssertEqual(DeliveryOptions(targetSeconds: 30).ringtoneFrames(rate: 48000), 1_440_000)
        let sound = SoundOptions(volume: 0.5, fadeIn: 1, fadeOut: 2)
        XCTAssertEqual(sound.gain(at: 0, total: 480_000, rate: 48000), 0)
        XCTAssertEqual(sound.gain(at: 24_000, total: 480_000, rate: 48000), 0.25)
        XCTAssertEqual(sound.gain(at: 479_999 - 48_000, total: 480_000, rate: 48000), 0.25)
        XCTAssertEqual(sound.gain(at: 479_999, total: 480_000, rate: 48000), 0)
    }

    func testRendererJoinsRetainedFramesAndReadsBackPCMFormats() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("input.wav")
        let input = source(frames: 144_000)
        let pcm = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true))
        do {
            let writer = try AVAudioFile(forWriting: url, settings: pcm.settings,
                                         commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = try XCTUnwrap(MediaIO.pcmBuffer(pcm, frames: 48_000))
            let data = try XCTUnwrap(buffer.int16ChannelData?[0])
            for level in [Int16(12_000), 25_000, -8_000] {
                for i in 0..<48_000 { data[i] = level }
                try writer.write(from: buffer)
            }
        }
        let excluded = FrameRange(start: 48_000, end: 96_000)
        let kept = try XCTUnwrap(excluded.excluding(from: input))
        let parts = kept.map { MediaIO.RenderPart(source: input, url: url, range: $0) }
        let options = DeliveryOptions(rate: 48000, channels: 1)
        let plan = MediaIO.RenderPlan(parts: parts, rate: 48000, channels: 1)
        for format in [ExportFormat.wav, .aiff] {
            let output = root.appendingPathComponent("cut." + format.ext)
            try MediaIO.render(plan, format: format, delivery: options, sound: SoundOptions(volume: 0.5), to: output)
            let cut = try AVAudioFile(forReading: output, commonFormat: .pcmFormatInt16, interleaved: true)
            XCTAssertEqual(cut.length, 96_000)
            cut.framePosition = 47_999
            let edge = try XCTUnwrap(MediaIO.pcmBuffer(cut.processingFormat, frames: 2))
            try cut.read(into: edge, frameCount: 2)
            let frames = try XCTUnwrap(edge.int16ChannelData?[0])
            XCTAssertEqual(frames[0], 6_000)
            XCTAssertEqual(frames[1], -4_000)
        }
        let crossfade = MediaIO.RenderPlan(parts: parts, rate: 48000, channels: 1, fade: 0.25)
        XCTAssertEqual(crossfade.frames, 84_000)
        let joined = MediaIO.RenderPlan(parts: parts + [parts[0]], rate: 48000, channels: 1,
                                       gap: 0.5, fade: 0, groupLengths: [2, 1])
        XCTAssertEqual(joined.gaps, [0, 24_000])
    }

    func testSavedBatchReworkOnlyChangesSelectedItemAndKeepsFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let library = MediaLibrary(root: root, cache: cache)
        _ = try await library.open()
        let fixture = root.appendingPathComponent("Lesson.wav")
        try MediaFixture.make(fixture, seconds: 2)
        let draft = try await library.importFile(fixture, kind: .audio)
        let assets = await library.snapshot()
        let source = try XCTUnwrap(assets.sources.first)
        let first = ExportSpec(draftID: draft.id, sourceID: source.id,
                               selection: .init(start: 0, end: Int64(source.rate)), format: .wav, chapter: "Opening")
        var second = first
        second.selection = .init(start: Int64(source.rate), end: source.frames)
        second.chapter = "Questions"
        second.delivery = DeliveryOptions(targetBytes: 100)
        let batch = try await library.enqueue([first, second], kind: .split)
        let outcome = try await library.run(batch.id)
        XCTAssertEqual(outcome.records.count, 2)
        XCTAssertNil(outcome.records[0].deliveryIssue)
        XCTAssertEqual(outcome.records[1].deliveryIssue, .targetSize)
        XCTAssertTrue(outcome.records[1].fileName.contains("Questions"))

        second.delivery = DeliveryOptions(targetBytes: 1_000_000)
        let replacement = try await library.enqueue([second], kind: .single, replacing: [outcome.records[1].id])
        let revised = try await library.run(replacement.id)
        let reopened = try await MediaLibrary(root: root, cache: cache).open()
        XCTAssertEqual(reopened.batches?.first?.items.map(\.id), [outcome.records[0].id, revised.records[0].id])
        let originalAvailable = await library.available(outcome.records[1])
        XCTAssertTrue(originalAvailable)
    }

    func testAdvertisedEncodersWriteReadableRequestedSettings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(root: root, cache: root.appendingPathComponent("cache"))
        _ = try await library.open()
        let fixture = root.appendingPathComponent("Roundtrip.wav")
        try MediaFixture.make(fixture, seconds: 2)
        let draft = try await library.importFile(fixture, kind: .audio)
        let formats = ExportFormat.allCases.filter(MediaIO.encoderAvailable)
        XCTAssertTrue(formats.contains(.m4a))
        XCTAssertTrue(formats.contains(.aiff))
        for format in formats {
            let rate = format == .ac3 ? 48000 : 44100
            for mode in format == .mp3 ? [BitRateMode.cbr, .vbr] : [.cbr] {
                let spec = ExportSpec(draftID: draft.id, sourceID: draft.sourceID, selection: draft.selection, format: format,
                                      delivery: DeliveryOptions(rate: rate, channels: 2, kilobits: 128, mode: mode))
                let job = try await library.enqueue([spec], kind: .single)
                let result = try await library.run(job.id)
                let record = try XCTUnwrap(result.records.first, "\(format) \(mode)")
                let path = await library.exportURL(record)
                let output = try AVAudioFile(forReading: path)
                XCTAssertEqual(output.fileFormat.sampleRate, Double(rate))
                XCTAssertEqual(output.fileFormat.channelCount, 2)
                XCTAssertEqual(record.seconds, 2, accuracy: format.isLossless ? 1.0 / Double(rate) : 0.09)
            }
        }
    }

    func testMilestoneSnapshotsKeepThresholdTotalsWithoutSourceFiles() throws {
        var progress = SharingProgress()
        for _ in 0..<21 {
            let asset = source()
            let spec = ExportSpec(draftID: UUID(), sourceID: asset.id, selection: asset.audioFrames,
                                  format: .wav, kept: [.init(start: 0, end: 48000)])
            _ = progress.record(source: asset, spec: spec)
        }
        let restored = try JSONDecoder().decode(SharingProgress.self, from: JSONEncoder().encode(progress))
        XCTAssertEqual(restored.unlocked, [Milestone(count: 5, seconds: 5), Milestone(count: 20, seconds: 20)])
    }
}
