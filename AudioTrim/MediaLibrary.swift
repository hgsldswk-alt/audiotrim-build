import AVFoundation
import CryptoKit
import Foundation

actor MediaLibrary {
    struct JobResult {
        var records: [ExportRecord]
        var milestone: Milestone?
    }

    let root: URL
    let cache: URL
    private var state = LibraryState()
    private var opened = false
    private let files = FileManager.default
    private let availableCapacity: @Sendable (URL) -> Int64?
    private static let fileOverhead: Int64 = 1_048_576
    private var running: UUID?

    init(root: URL, cache: URL, availableCapacity: @escaping @Sendable (URL) -> Int64? = { folder in
        guard let bytes = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
        else { return nil }
        return Int64(bytes)
    }) {
        self.root = root
        self.cache = cache
        self.availableCapacity = availableCapacity
    }

    private var manifest: URL { root.appendingPathComponent("library.json") }
    private var media: URL { root.appendingPathComponent("Sources", isDirectory: true) }
    private var exports: URL { root.appendingPathComponent("Exports", isDirectory: true) }
    private var inbox: URL { root.appendingPathComponent("Imports", isDirectory: true) }

    func open() throws -> LibraryState {
        if opened { return state }
        for folder in [root, media, exports, inbox, cache] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if files.fileExists(atPath: manifest.path) {
            let loaded = try JSONDecoder().decode(LibraryState.self, from: Data(contentsOf: manifest))
            guard loaded.version == 1 else { throw ClipFailure.data }
            state = loaded
            if state.records.contains(where: { $0.deliveryIssue == nil }) {
                state.progress.coreReviewProgress = .recording(state.progress.coreReviewProgress)
            }
            for index in state.drafts.indices {
                let draft = state.drafts[index]
                guard let source = state.source(for: draft),
                      draft.selection.isValid(total: source.frames, rate: source.rate) else {
                    throw ClipFailure.data
                }
                state.drafts[index].zoom = min(32, max(1, draft.zoom))
                state.drafts[index].center = min(1, max(0, draft.center))
            }
        }
        let known = Set(state.sources.map { $0.id.uuidString })
        for url in try files.contentsOfDirectory(at: media, includingPropertiesForKeys: nil)
            where !known.contains(url.lastPathComponent) {
            try? files.removeItem(at: url)
        }
        for url in try files.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) {
            try? files.removeItem(at: url)
        }
        for folder in try files.contentsOfDirectory(at: exports, includingPropertiesForKeys: nil) {
            for url in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                where url.deletingPathExtension().lastPathComponent == "partial" {
                try? files.removeItem(at: url)
            }
        }
        let shared = cache.appendingPathComponent("Shared", isDirectory: true)
        let expired = Date().addingTimeInterval(-86_400)
        for url in (try? files.contentsOfDirectory(at: shared, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            if let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate, created < expired {
                try? files.removeItem(at: url)
            }
        }
        opened = true
        return state
    }

    func snapshot() -> LibraryState { state }

    private func write(_ next: LibraryState) throws {
        do {
            try JSONEncoder().encode(next).write(to: manifest, options: .atomic)
            state = next
        } catch { throw MediaIO.map(error, fallback: .data) }
    }

    @discardableResult func save(_ draft: Draft, coreAction: Bool = false) throws -> CoreReviewProgress? {
        guard let index = state.drafts.firstIndex(where: { $0.id == draft.id }),
              state.drafts[index].updatedAt <= draft.updatedAt,
              let asset = state.source(for: draft),
              draft.selection.isValid(total: asset.frames, rate: asset.rate) else { return nil }
        var next = state
        if coreAction {
            next.progress.coreReviewProgress = .recording(next.progress.coreReviewProgress)
        }
        next.drafts[index] = draft
        try write(next)
        return coreAction ? next.progress.coreReviewProgress : nil
    }

    private func folder(for source: SourceAsset) -> URL {
        media.appendingPathComponent(source.id.uuidString, isDirectory: true)
    }

    func pcmURL(_ source: SourceAsset) -> URL { folder(for: source).appendingPathComponent("audio.caf") }
    private func waveURL(_ source: SourceAsset) -> URL { cache.appendingPathComponent(source.id.uuidString + ".plist") }

    func wave(_ source: SourceAsset) throws -> WavePeaks {
        let location = waveURL(source)
        if let data = try? Data(contentsOf: location),
           let value = try? PropertyListDecoder().decode(WavePeaks.self, from: data) { return value }
        let result = try MediaIO.wave(for: pcmURL(source), rate: source.rate)
        storeWave(result, at: location)
        return result
    }

    private func storeWave(_ wave: WavePeaks, at url: URL) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        if let data = try? encoder.encode(wave) { try? data.write(to: url, options: .atomic) }
    }

    func importFile(_ url: URL, kind: SourceKind, displayName: String? = nil,
                    usingAccess acquired: Bool = false,
                    progress: @escaping MediaProgress.Report = { _ in }) async throws -> Draft {
        var accessForCopy = acquired
        defer { if accessForCopy { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL else { throw ClipFailure.access }
        try Task.checkCancellation()
        let id = UUID()
        let staging = inbox.appendingPathComponent(id.uuidString, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        let extensionName = url.pathExtension
        let original = staging.appendingPathComponent("original").appendingPathExtension(extensionName)
        accessForCopy = false
        let capacity = availableCapacity
        let checkSpace: (Int64) throws -> Void = { bytes in
            try Self.checkSpace(bytes, in: staging, using: capacity)
        }
        let fingerprint = try await Self.copy(url, to: original, usingAccess: acquired,
                                              checkSpace: checkSpace, progress: progress)
        try Task.checkCancellation()
        if let source = state.sources.first(where: {
            $0.hash == fingerprint.hash && files.fileExists(atPath: pcmURL($0).path)
        }), let draft = state.drafts.filter({ $0.sourceID == source.id }).max(by: { $0.updatedAt < $1.updatedAt }) {
            return draft
        }
        let decoded = try await MediaIO.decode(original, to: staging.appendingPathComponent("audio.caf"),
                                               checkSpace: checkSpace, progress: progress)
        try Task.checkCancellation()
        let source = SourceAsset(id: id, originalName: displayName ?? url.lastPathComponent,
                                 storedName: original.lastPathComponent, kind: kind, hash: fingerprint.hash,
                                 trackIndex: decoded.track, rate: decoded.rate, channels: decoded.channels,
                                 frames: decoded.frames, bytes: fingerprint.bytes)
        let draft = Draft(source: source)
        let destination = folder(for: source)
        try files.moveItem(at: staging, to: destination)
        var next = state
        next.sources.append(source)
        next.drafts.append(draft)
        do { try write(next) }
        catch {
            try? files.removeItem(at: destination)
            throw error
        }
        storeWave(decoded.wave, at: waveURL(source))
        return draft
    }

    private static func checkSpace(_ bytes: Int64, in folder: URL, using capacity: (URL) -> Int64?) throws {
        guard let free = capacity(folder), free >= 0 else { return }
        guard bytes <= free, free - bytes >= fileOverhead else { throw ClipFailure.storage }
    }

    private static func copy(_ url: URL, to destination: URL, usingAccess acquired: Bool,
                             checkSpace: @escaping (Int64) throws -> Void,
                             progress: @escaping MediaProgress.Report) async throws -> (hash: String, bytes: Int64) {
        let access = acquired || url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        progress(.init(stage: .copy))
        if (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw ClipFailure.cloud
        }
        let coordinator = NSFileCoordinator()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            var coordinationError: NSError?
            var result: Result<(String, Int64), Error>?
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
                result = Result {
                    try Task.checkCancellation()
                    let values = try? readable.resourceValues(forKeys: [.fileSizeKey, .ubiquitousItemDownloadingStatusKey])
                    if values?.ubiquitousItemDownloadingStatus == .notDownloaded {
                        try? FileManager.default.startDownloadingUbiquitousItem(at: readable)
                        throw ClipFailure.cloud
                    }
                    let size = values?.fileSize
                    if let size, size > 0 {
                        try checkSpace(Int64(size))
                        progress(.init(stage: .copy, fraction: 0))
                    }
                    let input = try FileHandle(forReadingFrom: readable)
                    defer { try? input.close() }
                    guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                        throw ClipFailure.storage
                    }
                    let output = try FileHandle(forWritingTo: destination)
                    defer { try? output.close() }
                    var hash = SHA256()
                    var length: Int64 = 0
                    while let piece = try input.read(upToCount: 1_048_576), !piece.isEmpty {
                        try Task.checkCancellation()
                        hash.update(data: piece)
                        length += Int64(piece.count)
                        try output.write(contentsOf: piece)
                        if let size, size > 0 {
                            progress(.init(stage: .copy, fraction: min(0.99, Double(length) / Double(size))))
                        }
                    }
                    guard length > 0 else { throw ClipFailure.damaged }
                    try output.synchronize()
                    return (hash.finalize().map { String(format: "%02x", $0) }.joined(), length)
                }
            }
            try Task.checkCancellation()
            do {
                if let coordinationError { throw coordinationError }
                guard let result else { throw ClipFailure.access }
                return try result.get()
            } catch { throw MediaIO.map(error, fallback: .access) }
        } onCancel: {
            coordinator.cancel()
        }
    }

    func readSelection(_ url: URL, usingAccess acquired: Bool = false) throws -> SelectionCode {
        let access = acquired || url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<SelectionCode, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            result = Result {
                let file = try FileHandle(forReadingFrom: readable)
                defer { try? file.close() }
                return try SelectionCode.decode(data: file.read(upToCount: SelectionCode.maxSize + 1) ?? Data())
            }
        }
        if coordinationError != nil { throw ClipFailure.access }
        guard let result else { throw ClipFailure.access }
        return try result.get()
    }

    func readRecipe(_ url: URL, usingAccess acquired: Bool = false) throws -> Recipe {
        let access = acquired || url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Recipe, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            result = Result {
                let file = try FileHandle(forReadingFrom: readable)
                defer { try? file.close() }
                return try Recipe.decode(file.read(upToCount: Recipe.maxBytes + 1) ?? Data())
            }
        }
        guard coordinationError == nil, let result else { throw ClipFailure.access }
        return try result.get()
    }

    @discardableResult
    func addRecipe(_ recipe: Recipe) throws -> SavedRecipe {
        let entry = SavedRecipe(recipe: try recipe.checked())
        var next = state
        next.presets = (next.presets ?? []) + [entry]
        try write(next)
        return entry
    }

    func deleteRecipe(_ entry: SavedRecipe) throws {
        var next = state
        next.presets?.removeAll { $0.id == entry.id }
        try write(next)
    }

    func apply(_ code: SelectionCode, to sourceID: UUID) throws -> Draft {
        guard let source = state.sources.first(where: { $0.id == sourceID }), code.matches(source) else {
            throw ClipFailure.differentSource
        }
        var draft = Draft(source: source)
        draft.selection = code.range
        var next = state
        next.drafts.append(draft)
        try write(next)
        return draft
    }

    func enqueue(_ specs: [ExportSpec], kind: JobKind, replacing: [UUID] = []) throws -> ExportJob {
        guard !specs.isEmpty else { throw ClipFailure.data }
        var taken = Set(state.records.map(\.fileName))
        taken.formUnion(state.jobs.flatMap { $0.items.map(\.fileName) })
        let items = try specs.enumerated().map { index, spec -> ExportItem in
            guard let source = state.sources.first(where: { $0.id == spec.sourceID }),
                  spec.selection.isValid(total: source.frames, rate: source.rate) else { throw ClipFailure.data }
            if let merge = spec.merge { _ = try mergeSources(merge) }
            let base = String(source.title.filter { !$0.isNewline && !$0.isASCIIControl && !"/\\:".contains($0) }.prefix(48))
            let suffix = spec.merge != nil ? L.t("merge.title") : (spec.format == .m4r ? "Ringtone" : "Clip")
            let chapter = spec.chapter.map { String($0.filter { !$0.isNewline && !$0.isASCIIControl && !"/\\:".contains($0) }.prefix(48)) }
            let stem = (base.isEmpty ? "Audio" : base) + " - " + (chapter.flatMap { $0.isEmpty ? nil : $0 } ?? suffix)
            var name = "\(stem).\(spec.format.ext)"
            var number = 2
            while !taken.insert(name).inserted {
                name = "\(stem) \(number).\(spec.format.ext)"
                number += 1
            }
            return ExportItem(spec: spec, fileName: name, replaces: replacing.indices.contains(index) ? replacing[index] : nil)
        }
        let job = ExportJob(kind: kind, authorizedAt: Date(), items: items,
                            isRevision: replacing.isEmpty ? nil : true)
        var next = state
        next.jobs.append(job)
        try write(next)
        return job
    }

    func run(_ id: UUID, only itemID: UUID? = nil,
             progress: @escaping MediaProgress.Report = { _ in }) async throws -> JobResult {
        guard running == nil, let job = state.jobs.first(where: { $0.id == id }) else { throw ClipFailure.data }
        running = id
        defer { running = nil }
        var result = JobResult(records: [], milestone: nil)
        let items = job.items.filter { itemID == nil || $0.id == itemID }
        for (index, item) in items.enumerated() {
            if Task.isCancelled { break }
            if state.records.contains(where: { $0.id == item.id && available($0) }) { continue }
            guard let source = state.sources.first(where: { $0.id == item.spec.sourceID }) else { continue }
            let report: MediaProgress.Report = { value in
                let fraction = value.fraction.map { (Double(index) + $0) / Double(items.count) }
                progress(.init(stage: .export, fraction: fraction, item: index + 1, total: items.count))
            }
            report(.init(stage: .export, fraction: 0))
            do {
                let record = try await produce(item, source: source, progress: report)
                var next = state
                let isNew = !next.records.contains { $0.id == record.id }
                next.records.removeAll { $0.id == record.id }
                next.records.append(record)
                updateFailure(nil, id: id, item: item.id, in: &next)
                if let previous = item.replaces, record.deliveryIssue == nil {
                    replaceBatchItem(previous, with: item, excluding: id, in: &next)
                }
                let qualified = record.deliveryIssue == nil
                if qualified { next.progress.coreReviewProgress = .recording(next.progress.coreReviewProgress) }
                let milestone = isNew && qualified && item.spec.merge == nil
                    ? next.progress.record(source: source, spec: item.spec) : nil
                try write(next)
                if let milestone { result.milestone = milestone }
            } catch {
                var next = state
                let issue = MediaIO.map(error, fallback: .export)
                updateFailure(issue, id: id, item: item.id, in: &next)
                try write(next)
                if issue == .paused || Task.isCancelled { break }
            }
        }
        let records = Dictionary(uniqueKeysWithValues: state.records.map { ($0.id, $0) })
        result.records = job.items.compactMap { records[$0.id] }.filter { available($0) }
        if result.records.count == job.items.count {
            var next = state
            let archived = next.jobs.first { $0.id == id } ?? job
            next.jobs.removeAll { $0.id == id }
            if job.isRevision != true && (job.kind == .split || job.kind == .batch) {
                next.batches = (next.batches ?? []).filter { $0.id != job.id } + [archived]
            }
            try write(next)
        }
        return result
    }

    private func replaceBatchItem(_ previous: UUID, with item: ExportItem, excluding jobID: UUID,
                                  in next: inout LibraryState) {
        func replace(in jobs: inout [ExportJob]) {
            for index in jobs.indices where jobs[index].id != jobID {
                if let position = jobs[index].items.firstIndex(where: { $0.id == previous }) {
                    jobs[index].items[position] = item
                }
            }
        }
        replace(in: &next.jobs)
        if var batches = next.batches {
            replace(in: &batches)
            next.batches = batches
        }
        let completed = next.jobs.filter { job in
            job.id != jobID && job.items.contains { $0.id == item.id }
                && job.items.allSatisfy { entry in next.records.contains { $0.id == entry.id && available($0) } }
        }
        next.jobs.removeAll { job in completed.contains { $0.id == job.id } }
        let archived = completed.filter { $0.isRevision != true && ($0.kind == .split || $0.kind == .batch) }
        if !archived.isEmpty { next.batches = (next.batches ?? []) + archived }
    }

    func preview(_ plan: MediaIO.RenderPlan, sound: SoundOptions, at url: URL,
                 gainOffset: Int64 = 0, gainTotal: Int64? = nil) throws {
        try Self.checkSpace(Int64(plan.frames) * Int64(plan.channels * 2), in: root, using: availableCapacity)
        try MediaIO.render(plan, format: .wav, delivery: DeliveryOptions(), sound: sound, to: url,
                           gainOffset: gainOffset, gainTotal: gainTotal)
    }

    private func updateFailure(_ error: ClipFailure?, id: UUID, item: UUID, in next: inout LibraryState) {
        guard let index = next.jobs.firstIndex(where: { $0.id == id }),
              let position = next.jobs[index].items.firstIndex(where: { $0.id == item }) else { return }
        next.jobs[index].items[position].failure = error
    }

    private func produce(_ item: ExportItem, source: SourceAsset,
                         progress: @escaping MediaProgress.Report) async throws -> ExportRecord {
        let spec = item.spec
        let options = spec.delivery ?? DeliveryOptions()
        let parts: [MediaIO.RenderPart]
        if let merge = spec.merge {
            let sources = try mergeSources(merge)
            let ranges = merge.ranges ?? sources.map(\.audioFrames)
            guard ranges.count == sources.count else { throw ClipFailure.data }
            parts = zip(sources, ranges).map { .init(source: $0, url: pcmURL($0), range: $1) }
        } else {
            parts = spec.ranges.map { .init(source: source, url: pcmURL(source), range: $0) }
        }
        guard !parts.isEmpty, parts.allSatisfy({
            $0.range.start >= 0 && $0.range.end <= $0.source.frames && $0.range.count > 0
        }), options.valid else { throw ClipFailure.data }
        let rate = options.rate(for: source.rate, format: spec.format)
        let legacyMerge = spec.merge?.ranges == nil && spec.merge != nil && spec.delivery == nil
            && spec.sound == nil && spec.format == .m4a
        let channels = options.channelCount(parts.map { $0.source.channels }.max() ?? source.channels)
        let plan = MediaIO.RenderPlan(parts: parts, rate: rate, channels: channels, gap: spec.merge?.gap.seconds ?? 0,
                                      fade: spec.merge?.crossfade ?? 0, groupLengths: spec.merge?.groupLengths,
                                      frameLimit: spec.format == .m4r ? options.ringtoneFrames(rate: rate) : nil)
        let expected = plan.seconds
        guard spec.format != .m4r || expected <= ExportFormat.ringtoneSeconds + 0.001 else {
            throw ClipFailure.ringtoneLength
        }
        let destination = exportURL(id: item.id, name: item.fileName)
        let folder = destination.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        if files.fileExists(atPath: destination.path) {
            if let recovered = try? validate(destination, item: item, expected: expected, rate: rate, channels: legacyMerge ? nil : channels) { return recovered }
            try files.removeItem(at: destination)
        }
        let budget = options.estimatedBytes(format: spec.format, rate: rate, channels: channels, seconds: expected)
        try Self.checkSpace(budget, in: folder, using: availableCapacity)
        try Task.checkCancellation()
        let partial = folder.appendingPathComponent("partial").appendingPathExtension(item.spec.format.ext)
        try? files.removeItem(at: partial)
        defer { try? files.removeItem(at: partial) }
        if legacyMerge, let merge = spec.merge {
            try await MediaIO.merge(parts.map { (source: $0.source, url: $0.url) }, gap: merge.gap, to: partial, progress: progress)
        } else if spec.needsRender || (spec.format != .wav && spec.format != .m4a && spec.format != .m4r) {
            let sound = spec.sound ?? SoundOptions(fadeIn: spec.fade ?? 0, fadeOut: spec.fade ?? 0)
            try MediaIO.render(plan, format: spec.format, delivery: options, sound: sound, to: partial, progress: progress)
        } else {
            try await MediaIO.export(spec, source: source, from: pcmURL(source), to: partial, progress: progress)
        }
        try Task.checkCancellation()
        var record = try validate(partial, item: item, expected: expected, rate: rate, channels: legacyMerge ? nil : channels)
        try Task.checkCancellation()
        try files.moveItem(at: partial, to: destination)
        if let previous = state.records.first(where: { $0.id == item.id }) { record.createdAt = previous.createdAt }
        return record
    }

    private func mergeSources(_ merge: MergeSpec) throws -> [SourceAsset] {
        guard merge.sourceIDs.count >= 2 else { throw ClipFailure.data }
        let sources = Dictionary(uniqueKeysWithValues: state.sources.map { ($0.id, $0) })
        return try merge.sourceIDs.map {
            guard let source = sources[$0] else { throw ClipFailure.data }
            return source
        }
    }

    private func validate(_ url: URL, item: ExportItem, expected: Double, rate: Int, channels: Int?) throws -> ExportRecord {
        let audio = try AVAudioFile(forReading: url)
        let seconds = Double(audio.length) / audio.fileFormat.sampleRate
        let tolerance = item.spec.format.isLossless ? 1 / Double(rate) : (item.spec.format == .aac ? 0.09 : 0.06)
        guard audio.fileFormat.streamDescription.pointee.mFormatID == item.spec.format.audioCodec,
              channels.map({ audio.fileFormat.sampleRate == Double(rate)
                && audio.fileFormat.channelCount == AVAudioChannelCount($0) }) ?? true,
              seconds.isFinite, seconds > 0, abs(seconds - expected) <= tolerance,
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { throw ClipFailure.export }
        return ExportRecord(id: item.id, spec: item.spec, fileName: item.fileName,
                            seconds: seconds, bytes: Int64(size), replaces: item.replaces)
    }

    private func exportURL(id: UUID, name: String) -> URL {
        exports.appendingPathComponent(id.uuidString, isDirectory: true).appendingPathComponent(name)
    }

    func exportURL(_ record: ExportRecord) -> URL { exportURL(id: record.id, name: record.fileName) }
    func available(_ record: ExportRecord) -> Bool { files.fileExists(atPath: exportURL(record).path) }
    func availableRecords() -> Set<UUID> { Set(state.records.filter { available($0) }.map(\.id)) }

    func rebuild(_ record: ExportRecord, progress: @escaping MediaProgress.Report = { _ in }) async throws -> ExportRecord {
        guard running == nil, state.records.contains(where: { $0.id == record.id }),
              let source = state.sources.first(where: { $0.id == record.spec.sourceID }) else { throw ClipFailure.data }
        running = record.id
        defer { running = nil }
        let updated = try await produce(ExportItem(id: record.id, spec: record.spec, fileName: record.fileName, replaces: record.replaces),
                                        source: source, progress: progress)
        var next = state
        if let index = next.records.firstIndex(where: { $0.id == record.id }) { next.records[index] = updated }
        if updated.deliveryIssue == nil { next.progress.coreReviewProgress = .recording(next.progress.coreReviewProgress) }
        try write(next)
        return updated
    }

    func deleteFile(_ record: ExportRecord) throws {
        guard running == nil else { throw ClipFailure.data }
        if available(record) { try files.removeItem(at: exportURL(record)) }
    }

    func sourceBytes(_ source: SourceAsset) -> Int64 {
        let pcm = (try? pcmURL(source).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return source.bytes + Int64(pcm)
    }

    func deleteDraft(_ draft: Draft) throws {
        guard running == nil else { throw ClipFailure.data }
        var next = state
        let records = next.records.filter { $0.spec.draftID == draft.id }
        let items = next.jobs.flatMap(\.items).filter { $0.spec.draftID == draft.id }
        next.records.removeAll { $0.spec.draftID == draft.id }
        for index in next.jobs.indices { next.jobs[index].items.removeAll { $0.spec.draftID == draft.id } }
        next.jobs.removeAll { $0.items.isEmpty }
        if var batches = next.batches {
            for index in batches.indices { batches[index].items.removeAll { $0.spec.draftID == draft.id } }
            next.batches = batches.filter { !$0.items.isEmpty }
        }
        next.drafts.removeAll { $0.id == draft.id }
        let retained = Set(next.drafts.map(\.sourceID)
            + next.records.flatMap { $0.spec.merge?.sourceIDs ?? [] }
            + next.jobs.flatMap(\.items).flatMap { $0.spec.merge?.sourceIDs ?? [] })
        let unusedSources = next.sources.filter { !retained.contains($0.id) }
        next.sources.removeAll { !retained.contains($0.id) }
        try write(next)
        for id in Set(records.map(\.id) + items.map(\.id)) {
            try? files.removeItem(at: exports.appendingPathComponent(id.uuidString))
        }
        for source in unusedSources {
            try? files.removeItem(at: folder(for: source))
            try? files.removeItem(at: waveURL(source))
        }
    }

    func markReviewRequested(version: String) throws {
        var next = state
        guard next.progress.claimReview(version: version) else { return }
        try write(next)
    }
}

private extension Character {
    var isASCIIControl: Bool { unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }
}
