import AVFoundation
import Foundation
import XCTest

final class CoreTests: XCTestCase {
    private let rate = 48000

    private func media(hash: String = String(repeating: "a", count: 64)) -> SourceAsset {
        SourceAsset(id: UUID(), originalName: "sample.wav", storedName: "original.wav", kind: .audio,
                    hash: hash, trackIndex: 0, rate: rate, channels: 1, frames: 48 * Int64(rate), bytes: 500)
    }

    func testPresetsUseSourceAndHandleShortFiles() {
        let total: Int64 = 2_313_600
        let range = ClipPreset.both.range(total: total, rate: rate)
        XCTAssertEqual(range, FrameRange(start: 48_000, end: 2_265_600))
        XCTAssertEqual(ClipPreset.both.range(total: total, rate: rate), range)
        XCTAssertEqual(ClipPreset.head.range(total: total, rate: rate)?.start, 48_000)
        XCTAssertNil(ClipPreset.both.range(total: 96_000, rate: rate))
        XCTAssertNil(ClipPreset.both.range(total: 100_799, rate: rate))
        XCTAssertNotNil(ClipPreset.both.range(total: 100_800, rate: rate))
        XCTAssertNil(ClipPreset.head.range(total: 3, rate: rate))
        XCTAssertEqual(ClipPreset.all.range(total: 3, rate: rate), .init(start: 0, end: 3))
    }

    func testTimeRangeAndCuts() {
        XCTAssertEqual(ClipClock.parse("01:02:03.45", rate: rate), 178_725_600)
        XCTAssertEqual(ClipClock.parse("01:01,25", rate: rate), 2_940_000)
        for value in ["-1", "00:60", "1:60:01", "1e9", "NaN", "::1", "0.0.1", "9999999999999999999"] {
            XCTAssertNil(ClipClock.parse(value, rate: rate), value)
        }
        let range = FrameRange(start: 0, end: 48_000)
        XCTAssertEqual(range.movingStart(90_000, total: 48_000, rate: rate).start, 43_200)
        XCTAssertEqual(range.movingEnd(-1, total: 48_000, rate: rate).end, 4_800)
        XCTAssertEqual(range.segments(cuts: [36_000, 12_000, 12_000], total: 48_000, rate: rate)?.map(\.count),
                       [12_000, 24_000, 12_000])
        XCTAssertNil(range.segments(cuts: [12_000, 13_000], total: 48_000, rate: rate))
        XCTAssertFalse(FrameRange(start: 5000, end: 4999).isValid(total: 48_000, rate: rate))
    }

    func testTimeEntryPreservesExactFramesAndDistinguishesErrors() throws {
        let rate = 48_000
        let short = FrameRange(start: 0, end: 3_827)
        XCTAssertEqual(try ClipClock.editedRange(start: ClipClock.display(short.start, rate: rate),
                                                end: ClipClock.display(short.end, rate: rate),
                                                original: short, total: short.end, rate: rate), short)

        let original = FrameRange(start: 518_400_003, end: 518_880_137)
        let start = ClipClock.display(original.start, rate: rate)
        let end = ClipClock.display(original.end, rate: rate)
        XCTAssertEqual(try ClipClock.editedRange(start: start, end: end, original: original,
                                                total: original.end, rate: rate), original)
        XCTAssertEqual(try ClipClock.editedRange(start: "03:00:01.25", end: end, original: original,
                                                total: original.end, rate: rate),
                       FrameRange(start: 518_460_000, end: original.end))
        let total: Int64 = 48_410
        XCTAssertEqual(try ClipClock.editedRange(start: "0", end: ClipClock.display(total, rate: rate),
                                                original: .init(start: 0, end: 24_000), total: total, rate: rate),
                       FrameRange(start: 0, end: total))
        for (value, issue) in [("bad", TimeEntryIssue.formatError), ("-1", .outside),
                               ("03:00:11", .outside), ("03:00:09.94", .tooShort)] {
            XCTAssertThrowsError(try ClipClock.editedRange(start: value, end: end, original: original,
                                                           total: original.end, rate: rate)) {
                XCTAssertEqual($0 as? TimeEntryIssue, issue)
            }
        }
    }

    func testSplitDistinguishesCutLimitAndSpacing() {
        let original = media()
        let source = SourceAsset(id: original.id, originalName: original.originalName, storedName: original.storedName,
                                 kind: original.kind, hash: original.hash, trackIndex: original.trackIndex,
                                 rate: 48_000, channels: 1, frames: 5_000_000, bytes: original.bytes)
        var draft = Draft(source: source)
        XCTAssertEqual(draft.insertCut(1, source: source), .tooClose)
        for index in 1...Draft.cutLimit {
            XCTAssertNil(draft.insertCut(Int64(index * 48_000), source: source))
        }
        XCTAssertEqual(draft.insertCut(4_800_000, source: source), .limit)
        draft.cuts.removeLast()
        XCTAssertNil(draft.insertCut(4_800_000, source: source))
        XCTAssertEqual(draft.cuts.count, Draft.cutLimit)
    }

    func testWaveAndSelectionTokenValidation() throws {
        let peaks = WavePeaks(framesPerPeak: 10, peaks: Array(repeating: 0, count: 100) + Array(repeating: 32768, count: 100))
        let whole = peaks.values(in: .init(start: 0, end: 2000), bars: 2)
        XCTAssertEqual(whole, [0, 1])
        XCTAssertTrue(peaks.values(in: .init(start: 1100, end: 1700), bars: 7).allSatisfy { $0 == 1 })
        let source = media()
        let code = SelectionCode(source: source, range: FrameRange(start: 48_000, end: 96_000))
        let token = try code.token(prefix: "AudioTrim")
        XCTAssertEqual(try SelectionCode.decode(token: "Instructions\n" + token), code)
        XCTAssertEqual(try SelectionCode.decode(data: code.encoded()), code)
        XCTAssertTrue(code.matches(source))
        XCTAssertFalse(code.matches(media(hash: String(repeating: "b", count: 64))))
        XCTAssertThrowsError(try SelectionCode.decode(token: token + String(repeating: "x", count: 2048)))
        XCTAssertThrowsError(try SelectionCode.decode(token: "AC1:+=="))
        var future = code
        future.version = 2
        XCTAssertThrowsError(try SelectionCode.decode(data: future.encoded()))
        future.version = 1
        future.end = Int64.max
        XCTAssertThrowsError(try SelectionCode.decode(data: future.encoded()))
    }

    func testInstalledAppEnablesAllFeatures() {
        XCTAssertTrue(Launch.freePeriod)
    }

    func testCoreReviewRequiresFirstSuccessfulAction() throws {
        let empty = try JSONDecoder().decode(CoreReviewProgress.self, from: Data("{}".utf8))
        XCTAssertFalse(empty.isEligible)
        let progress = CoreReviewProgress.recording(empty)
        XCTAssertTrue(progress.isEligible)
        let data = try JSONEncoder().encode(progress)
        XCTAssertTrue(try JSONDecoder().decode(CoreReviewProgress.self, from: data).isEligible)
    }

    func testFirstSuccessfulActionAllowsOneReviewPerVersion() throws {
        var progress = SharingProgress()
        let firstVersion = String(1)
        let nextVersion = String(2)
        XCTAssertFalse(progress.claimReview(version: firstVersion))
        progress.coreReviewProgress = .recording(progress.coreReviewProgress)
        XCTAssertTrue(progress.claimReview(version: firstVersion))
        XCTAssertFalse(progress.claimReview(version: firstVersion))

        let stored = try JSONEncoder().encode(progress)
        progress = try JSONDecoder().decode(SharingProgress.self, from: stored)
        XCTAssertFalse(progress.claimReview(version: firstVersion))
        XCTAssertTrue(progress.claimReview(version: nextVersion))
        XCTAssertFalse(progress.claimReview(version: nextVersion))
    }

    func testLegacyExportProgressKeepsSuccessAndReviewedVersion() throws {
        struct LegacyProgress: Encodable {
            let clipped: [String: Double] = [:]
            let effectiveExports = 1
            let exportDays: Set<Date> = []
            let shared = false
            let reviewedVersions: Set<String> = [String(1)]
            let shownMilestones: Set<Int> = []
        }
        let stored = try JSONEncoder().encode(LegacyProgress())
        var progress = try JSONDecoder().decode(SharingProgress.self, from: stored)
        XCTAssertFalse(progress.claimReview(version: String(1)))
        XCTAssertTrue(progress.claimReview(version: String(2)))
    }

    func testMilestonesDeduplicateBySource() {
        var progress = SharingProgress()
        var spec = ExportSpec(draftID: UUID(), sourceID: UUID(), selection: .init(start: 0, end: 96_000), format: .m4a)
        for number in 1...5 {
            let source = media(hash: String(repeating: String(number), count: 64))
            spec.sourceID = source.id
            let milestone = progress.record(source: source, spec: spec)
            XCTAssertEqual(milestone, number == 5 ? Milestone(count: 5, seconds: 10) : nil)
            XCTAssertNil(progress.record(source: source, spec: spec))
        }
    }

    func testFadeGainRampsAndOldSpecsDecode() throws {
        XCTAssertEqual(ExportFade.frames(seconds: 2, rate: 1000, total: 10_000), 2000)
        XCTAssertEqual(ExportFade.frames(seconds: 10, rate: 1000, total: 3000), 1500)
        XCTAssertEqual(ExportFade.frames(seconds: nil, rate: 1000, total: 3000), 0)
        XCTAssertEqual(ExportFade.gain(frame: 0, total: 10_000, fadeFrames: 2000), 0)
        XCTAssertEqual(ExportFade.gain(frame: 1000, total: 10_000, fadeFrames: 2000), 0.5, accuracy: 0.001)
        XCTAssertEqual(ExportFade.gain(frame: 5000, total: 10_000, fadeFrames: 2000), 1)
        XCTAssertEqual(ExportFade.gain(frame: 9999, total: 10_000, fadeFrames: 2000), 0)
        XCTAssertEqual(ExportFade.gain(frame: 0, total: 10_000, fadeFrames: 0), 1)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 1000, channels: 2, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let samples = try XCTUnwrap(buffer.int16ChannelData)[0]
        for i in 0..<8 { samples[i] = 1000 }
        MediaIO.applyFade(buffer, at: 0, total: 100, fadeFrames: 4)
        XCTAssertEqual([samples[0], samples[1], samples[2], samples[6]], [0, 0, 250, 750])
        let spec = ExportSpec(draftID: UUID(), sourceID: UUID(), selection: FrameRange(start: 0, end: 10), format: .wav)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)) as? [String: Any])
        json.removeValue(forKey: "fade")
        let old = try JSONDecoder().decode(ExportSpec.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.fade)
    }

    func testExactWAVAndAACAndLibraryRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Original.wav")
        try MediaFixture.make(url, seconds: 3.3)
        let reference = try Data(contentsOf: url)
        let path = root.appendingPathComponent("library")
        let cache = root.appendingPathComponent("cache")
        let library = MediaLibrary(root: path, cache: cache)
        _ = try await library.open()
        var draft = try await library.importFile(url, kind: .audio)
        let snapshot = await library.snapshot()
        let source = try XCTUnwrap(snapshot.source(for: draft))
        XCTAssertEqual(source.frames, 158_400)
        let range = FrameRange(start: 48_003, end: 106_499)
        draft.selection = range
        try await library.save(draft)
        let duplicate = try await library.importFile(url, kind: .audio)
        XCTAssertEqual(duplicate.id, draft.id)
        XCTAssertEqual(duplicate.selection, range)
        let specs = [ExportFormat.wav, .m4a, .m4r].map {
            ExportSpec(draftID: draft.id, sourceID: source.id, selection: range, format: $0)
        }
        let queue = try await library.enqueue(specs, kind: .batch)
        let reopened = MediaLibrary(root: path, cache: cache)
        let restored = try await reopened.open()
        XCTAssertEqual(restored.drafts.first?.selection, range)
        XCTAssertEqual(restored.jobs.first?.items.map(\.spec), specs)
        let version = String(1)
        XCTAssertFalse(restored.progress.eligibleForReview(version: version))
        let finished = try await reopened.run(queue.id)
        XCTAssertEqual(finished.records.count, 3)
        let exported = await reopened.snapshot()
        XCTAssertTrue(exported.progress.eligibleForReview(version: version))
        for record in finished.records {
            let output = await reopened.exportURL(record)
            XCTAssertEqual(output.pathExtension, record.spec.format.ext)
            let file = try AVAudioFile(forReading: output, commonFormat: .pcmFormatInt16, interleaved: true)
            if record.spec.format == .wav {
                XCTAssertEqual(file.length, range.count)
                let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
                input.framePosition = range.start
                let expected = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 2))
                let actual = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2))
                try input.read(into: expected)
                try file.read(into: actual)
                XCTAssertEqual(actual.int16ChannelData?.pointee[0], expected.int16ChannelData?.pointee[0])
                XCTAssertEqual(actual.int16ChannelData?.pointee[1], expected.int16ChannelData?.pointee[1])
            } else {
                XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, Double(range.count) / 48000, accuracy: 0.03)
            }
            try await reopened.deleteFile(record)
            let rebuilt = try await reopened.rebuild(record)
            XCTAssertEqual(rebuilt.id, record.id)
            XCTAssertEqual(rebuilt.spec, record.spec)
        }
        XCTAssertEqual(reference, try Data(contentsOf: url))
    }

    func testRingtoneLengthLimit() {
        XCTAssertTrue(ExportFormat.m4r.fits(FrameRange(start: 0, end: 30 * 48_000), rate: 48_000))
        XCTAssertFalse(ExportFormat.m4r.fits(FrameRange(start: 0, end: 31 * 48_000), rate: 48_000))
        XCTAssertEqual(ExportFormat.m4r.ext, "m4a")
        XCTAssertTrue(ExportFormat.m4a.fits(FrameRange(start: 0, end: 600 * 48_000), rate: 48_000))
        XCTAssertEqual(ExportFormat.m4r.codec, "M4A / AAC · Ringtone")
    }

    func testFirstEditedDraftSaveTracksReviewAfterPersisting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(UUID().uuidString).appendingPathExtension(ExportFormat.wav.rawValue)
        try MediaFixture.make(url, seconds: 2)
        let cache = root.appendingPathComponent(UUID().uuidString)
        let library = MediaLibrary(root: root, cache: cache)
        _ = try await library.open()
        var draft = try await library.importFile(url, kind: .audio)
        draft.selection.end /= 2
        _ = try await library.save(draft)
        let version = String(1)
        let before = await library.snapshot()
        XCTAssertFalse(before.progress.eligibleForReview(version: version))

        let saved = try await library.save(draft, coreAction: true)
        XCTAssertEqual(saved?.isEligible, true)
        let reopened = MediaLibrary(root: root, cache: cache)
        let after = try await reopened.open()
        XCTAssertTrue(after.progress.eligibleForReview(version: version))
    }

    func testImportPreflightsCopyAndPCMAndRemovesStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Original.wav")
        try MediaFixture.make(source, seconds: 1, rate: 44_100)
        XCTAssertEqual(MediaIO.pcmBytes(duration: 1, rate: 44_100, channels: 1), 88_200)
        XCTAssertEqual(MediaIO.pcmBytes(duration: 1, rate: 22_050, channels: 2), 192_000)
        XCTAssertNil(MediaIO.pcmBytes(duration: .nan, rate: 44_100, channels: 1))
        for phase in [MediaProgress.Stage.copy, .decode] {
            let libraryRoot = root.appendingPathComponent(phase.rawValue)
            let library = MediaLibrary(root: libraryRoot, cache: libraryRoot.appendingPathComponent("Cache")) { folder in
                let alreadyCopied = FileManager.default.fileExists(atPath: folder.appendingPathComponent("original.wav").path)
                return (phase == .decode) == alreadyCopied ? 1 : Int64.max
            }
            _ = try await library.open()
            do {
                _ = try await library.importFile(source, kind: .audio)
                XCTFail("Expected the storage preflight to fail")
            } catch let issue as ClipFailure {
                XCTAssertEqual(issue, .storage)
            }
            let snapshot = await library.snapshot()
            XCTAssertTrue(snapshot.drafts.isEmpty)
            for folder in ["Imports", "Sources"] {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: libraryRoot.appendingPathComponent(folder).path), [])
            }
        }
    }

    func testCancellationCleansUpImportAndLeavesExportRetryable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Original.wav")
        try MediaFixture.make(original, seconds: 2)
        let library = MediaLibrary(root: root, cache: root.appendingPathComponent("Cache")) { _ in nil }
        _ = try await library.open()
        let importTask = Task {
            try await library.importFile(original, kind: .audio) { update in
                if update.stage == .decode && (update.fraction ?? 0) > 0 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            _ = try await importTask.value
            XCTFail("Expected the import to be cancelled")
        } catch is CancellationError {}
        let cancelled = await library.snapshot()
        XCTAssertTrue(cancelled.drafts.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Imports").path), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))

        let draft = try await library.importFile(original, kind: .audio)
        let spec = ExportSpec(draftID: draft.id, sourceID: draft.sourceID, selection: draft.selection, format: .wav)
        let job = try await library.enqueue([spec], kind: .single)
        let id = try XCTUnwrap(job.items.first?.id)
        let exportTask = Task {
            try await library.run(job.id) { update in
                if (update.fraction ?? 0) > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let outcome = try await exportTask.value
        XCTAssertTrue(outcome.records.isEmpty)
        let pending = await library.snapshot()
        XCTAssertEqual(pending.jobs.first?.items.first?.failure, .paused)
        let version = String(1)
        XCTAssertFalse(pending.progress.eligibleForReview(version: version))
        let output = root.appendingPathComponent("Exports").appendingPathComponent(id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
        let retried = try await library.run(job.id)
        XCTAssertEqual(retried.records.map(\.id), [id])
        let exported = await library.snapshot()
        XCTAssertTrue(exported.progress.eligibleForReview(version: version))
    }

    func testWaveformCanBeRetriedWhenPCMBecomesAvailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Original.wav")
        try MediaFixture.make(original, seconds: 1)
        let cache = root.appendingPathComponent("Cache")
        let library = MediaLibrary(root: root, cache: cache)
        _ = try await library.open()
        let draft = try await library.importFile(original, kind: .audio)
        let snapshot = await library.snapshot()
        let source = try XCTUnwrap(snapshot.source(for: draft))
        let pcm = await library.pcmURL(source)
        let held = root.appendingPathComponent("held.caf")
        try FileManager.default.removeItem(at: cache.appendingPathComponent(source.id.uuidString + ".plist"))
        try FileManager.default.moveItem(at: pcm, to: held)
        do {
            _ = try await library.wave(source)
            XCTFail("Expected the waveform load to fail")
        } catch {}
        try FileManager.default.moveItem(at: held, to: pcm)
        let wave = try await library.wave(source)
        XCTAssertFalse(wave.levels.first?.isEmpty ?? true)
    }

    func testMergesOneSecondClipsWithEachGap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let firstURL = root.appendingPathComponent("First.wav")
        let secondURL = root.appendingPathComponent("Second.wav")
        try MediaFixture.make(firstURL, seconds: 1)
        try MediaFixture.make(secondURL, seconds: 1, rate: 44100)
        let library = MediaLibrary(root: root.appendingPathComponent("Library"), cache: root.appendingPathComponent("Cache"))
        _ = try await library.open()
        let first = try await library.importFile(firstURL, kind: .audio)
        let second = try await library.importFile(secondURL, kind: .audio)
        let state = await library.snapshot()
        let source = try XCTUnwrap(state.source(for: first))

        for gap in MergeGap.allCases {
            let merge = MergeSpec(sourceIDs: [first.sourceID, second.sourceID], gap: gap)
            let spec = ExportSpec(draftID: first.id, sourceID: source.id, selection: source.audioFrames,
                                  format: .m4a, merge: merge)
            let job = try await library.enqueue([spec], kind: .merge)
            let outcome = try await library.run(job.id)
            XCTAssertEqual(outcome.records.count, 1)
            let record = try XCTUnwrap(outcome.records.first)
            XCTAssertEqual(record.spec.merge, merge)
            let output = await library.exportURL(record)
            XCTAssertEqual(output.pathExtension, "m4a")
            let file = try AVAudioFile(forReading: output)
            XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 2 + gap.seconds, accuracy: 0.06)
            if gap == .one {
                try await library.deleteDraft(second)
                try await library.deleteFile(record)
                let rebuilt = try await library.rebuild(record)
                XCTAssertEqual(rebuilt.spec, record.spec)
                XCTAssertEqual(rebuilt.seconds, 3, accuracy: 0.06)
            }
        }
    }

    func testVideoAudioTrackAndMP3Resampling() async throws {
        let fixtures = Bundle(for: Self.self)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(root: root, cache: root.appendingPathComponent("Cache"))
        _ = try await library.open()
        let movie = try XCTUnwrap(fixtures.url(forResource: "routes", withExtension: "mp4"))
        let videoDraft = try await library.importFile(movie, kind: .video)
        let videoState = await library.snapshot()
        let track = try XCTUnwrap(videoState.source(for: videoDraft))
        XCTAssertEqual(track.trackIndex, 0)
        XCTAssertEqual(track.rate, 44100)
        XCTAssertEqual(track.channels, 1)
        XCTAssertEqual(Double(track.frames) / Double(track.rate), 1, accuracy: 0.10)
        let mp3 = try XCTUnwrap(fixtures.url(forResource: "short-stereo", withExtension: "mp3"))
        let audioDraft = try await library.importFile(mp3, kind: .audio)
        let audioState = await library.snapshot()
        let audio = try XCTUnwrap(audioState.source(for: audioDraft))
        XCTAssertEqual(audio.rate, 48000)
        XCTAssertEqual(audio.channels, 2)
        XCTAssertEqual(Double(audio.frames) / Double(audio.rate), 0.7, accuracy: 0.08)
        let silent = try XCTUnwrap(fixtures.url(forResource: "silent", withExtension: "mov"))
        do {
            _ = try await library.importFile(silent, kind: .video)
            XCTFail("A video without audio must not create a draft")
        } catch let failure as ClipFailure {
            XCTAssertEqual(failure, .noAudio)
        }
        let final = await library.snapshot()
        XCTAssertEqual(final.drafts.count, 2)
    }
}
