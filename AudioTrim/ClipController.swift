import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ClipController: ObservableObject {
    enum Panel: String, Identifiable {
        case settings, storage, recording, time, format, split, batch, tasks, result, results, history
        case card, shareSelection, importSelection, privacy
        case music, catalog, recipes, makeTrim, makeDelivery, importRecipe, scanRecipe, mergeDrafts, revise, milestones, ringtoneCard
        var id: String { rawValue }
    }

    enum Picker { case audio, video, audioOrVideo, selection, merge, recipe }
    struct Activity: Identifiable {
        let id = UUID()
        let urls: [URL]
        var text: String? = nil
        var items: [Any] { urls.map { $0 as Any } + (text.map { [$0 as Any] } ?? []) }
    }
    private struct Incoming {
        let url: URL
        let kind: SourceKind
        let displayName: String?
        let access: Bool
    }
    private struct ImportBatch {
        var items: [Incoming]
        var merge = false
        var multiple = false
        var matchesCode = false
        var sharedFolder: URL? = nil
    }

    struct MergeClip: Identifiable {
        let id = UUID()
        let draftID: UUID
        let source: SourceAsset
        let name: String
        let range: FrameRange
        var kept: [FrameRange]? = nil
        var ranges: [FrameRange] { kept ?? [range] }
        var durationFrames: Int64 { ranges.reduce(0) { $0 + $1.count } }
    }

    @Published private(set) var state = LibraryState()
    @Published private(set) var draft: Draft?
    @Published private(set) var peaks: WavePeaks?
    @Published private(set) var waveFailed = false
    @Published private(set) var availableRecords: Set<UUID> = []
    @Published private(set) var ready = false
    @Published private(set) var unavailable = false
    @Published private(set) var working = false
    @Published private(set) var progress: MediaProgress?
    @Published private(set) var cancelling = false
    @Published private(set) var preparingRecording = false
    @Published private(set) var playhead: Int64?
    @Published private(set) var undo: FrameRange?
    @Published private(set) var result: ExportRecord?
    @Published private(set) var resultRecords: [ExportRecord] = []
    private(set) var resultListMilestone: Milestone?
    @Published private(set) var resultBack: Panel?
    @Published private(set) var milestone: Milestone?
    @Published private(set) var code: SelectionCode?
    @Published private(set) var codeSource: SourceAsset?
    @Published private(set) var sourceSizes: [UUID: Int64] = [:]
    @Published private(set) var mergeClips: [MergeClip]? = nil
    @Published var mergeGap = MergeGap.none
    @Published var crossfade = 0.0
    @Published var delivery = DeliveryOptions()
    @Published var deliveryFormat = ExportFormat.m4a {
        didSet { if deliveryFormat != .mp3 && delivery.mode != .cbr { delivery.mode = .cbr } }
    }
    @Published var sound = SoundOptions()
    @Published private(set) var pendingRecipe: Recipe?
    @Published private(set) var recipeFilter: RecipeKind?
    @Published private(set) var revisions: [ExportItem] = []
    var revision: ExportItem? { revisions.first }
    @Published private(set) var fromHistory = false
    @Published var batchExportSelection: Set<UUID> = []
    private var viewingHistoricalSelection = false
    private var playbackFile: URL?
    @Published private(set) var revisionBatch: UUID?
    private var undoMode: Bool?
    private var reviewRemoval = false
    private var pendingRecipeURL: URL?
    private var recipeReturn: Panel?
    private var attachingShare = false
    private var previewRequest = UUID()
    private var mergeTransitionBefore: (gap: MergeGap, fade: Double)?
    @Published var mergeTransitionChanged = false
    let availableFormats = Set(ExportFormat.allCases.filter(MediaIO.encoderAvailable))
    @Published var fadeSeconds: Double = UserDefaults.standard.double(forKey: "export.fadeSeconds") {
        didSet { UserDefaults.standard.set(fadeSeconds, forKey: "export.fadeSeconds") }
    }
    @Published var panel: Panel?
    @Published var activity: Activity?
    @Published var failure: ClipFailure?
    @Published var notice: String?
    @Published var pickerShown = false
    @Published var picker = Picker.audio

    let audio = LocalAudio()
    let simulated: Bool
    let microphoneDenied: Bool
    #if DEBUG
    @Published private(set) var debugReviewCount = 0
    private var testReview: Bool { simulated && arguments.contains("-verify-review") }
    #endif
    private let library: MediaLibrary
    private let root: URL
    private let cache: URL
    private let arguments = ProcessInfo.processInfo.arguments
    private var incoming: [ImportBatch] = []
    private var failedImport: ImportBatch?
    private var queuedShares = Set<URL>()
    private var saveTask: Task<Void, Never>?
    private var waveTask: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var nextPanel: Panel?
    private var booting = false
    private var importingCodeSource = false
    private var originalReviewRange: FrameRange?
    private var resultPeaks: WavePeaks?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    var source: SourceAsset? { draft.flatMap { state.source(for: $0) } }
    var drafts: [Draft] { state.drafts.sorted { $0.updatedAt > $1.updatedAt } }
    var history: [ExportRecord] { state.records.filter { $0.spec.draftID == draft?.id }.sorted { $0.createdAt > $1.createdAt } }
    var cardPeaks: [Double] {
        guard let range = result?.spec.selection else { return [] }
        return resultPeaks?.values(in: range, bars: 88) ?? []
    }
    var resultSource: SourceAsset? { state.sources.first { $0.id == result?.spec.sourceID } }
    var selectedTypes: [UTType] {
        switch picker {
        case .audio, .merge: return [.audio] + ["mp3", "wav", "aac", "ac3", "m4a", "flac", "aiff", "m4p"]
            .compactMap { UTType(filenameExtension: $0, conformingTo: .audio) }
        case .video: return [.movie, .video]
        case .audioOrVideo: return [.audio, .movie, .video]
        case .selection: return [UTType(exportedAs: SelectionCode.typeIdentifier, conformingTo: .json)]
        case .recipe: return [UTType(exportedAs: Recipe.typeIdentifier, conformingTo: .json)]
        }
    }
    var pickerAllowsMultiple: Bool { Launch.freePeriod && !importingCodeSource && (picker == .audio || picker == .merge) }
    private var idleHome: Bool {
        ready && !unavailable && draft == nil && mergeClips == nil && panel == nil && nextPanel == nil
            && !working && !preparingRecording && !pickerShown && activity == nil
            && failure == nil && notice == nil && !audio.recording && !audio.interrupted
            && !attachingShare && pendingRecipeURL == nil && incoming.isEmpty
    }

    init() {
        #if DEBUG
        simulated = arguments.contains("-ui-testing")
        #else
        simulated = false
        #endif
        microphoneDenied = simulated && arguments.contains("-mic-denied")
        let manager = FileManager.default
        if simulated {
            let token = ProcessInfo.processInfo.environment["AUDIOTRIM_TEST_SANDBOX"].flatMap(UUID.init(uuidString:)) ?? UUID()
            root = manager.temporaryDirectory.appendingPathComponent("AudioTrim-UI-\(token.uuidString)", isDirectory: true)
            cache = root.appendingPathComponent("Cache", isDirectory: true)
        } else {
            root = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AudioTrim", isDirectory: true)
            cache = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AudioTrim", isDirectory: true)
        }
        library = MediaLibrary(root: root, cache: cache)
    }

    func boot() async {
        guard !ready, !booting else { return }
        booting = true
        defer { booting = false }
        if simulated && arguments.contains("-reset") {
            let folder = root
            await Task.detached { try? FileManager.default.removeItem(at: folder) }.value
        }
        do {
            state = try await library.open()
            availableRecords = await library.availableRecords()
            if simulated && (arguments.contains("-fixture") || arguments.contains("-open-fixture")) {
                let file = root.appendingPathComponent("fixtures").appendingPathComponent("podcast.wav")
                try await makeFixture(file)
                if arguments.contains("-open-fixture") {
                    receive(file, kind: .audio, displayName: L.t("fixture.name") + ".wav")
                } else {
                    _ = try await library.importFile(file, kind: .audio, displayName: L.t("fixture.name") + ".wav")
                    await refresh()
                }
            }
            if simulated && arguments.contains("-merge-fixture") {
                let fixtures = root.appendingPathComponent("fixtures")
                try await makeFixture(fixtures.appendingPathComponent("Opening.wav"), seconds: 3)
                try await makeFixture(fixtures.appendingPathComponent("Interview.wav"), seconds: 5)
            }
            #if DEBUG
            if simulated && arguments.contains("-partial-export") {
                try await preparePartialExportFixture()
                await refresh()
            }
            #endif
            ready = true
            #if DEBUG
            if simulated && arguments.contains("-recipe-fixture") {
                let recipe = Recipe(name: "Podcast intro", kind: .trim, trim: RelativeTrim(head: 2))
                _ = try await library.addRecipe(recipe)
                _ = try await library.addRecipe(Recipe(name: "30-second ringtone", kind: .delivery, format: .m4r,
                    delivery: DeliveryOptions(targetSeconds: 30)))
                await refresh()
                if arguments.contains("-open-recipe") {
                    let url = root.appendingPathComponent("Received").appendingPathExtension(Recipe.fileExtension)
                    try recipe.encoded().write(to: url, options: .atomic)
                    receive(url)
                }
            }
            #endif
            if simulated && arguments.contains("-code") {
                if let draft = drafts.first, let source = state.source(for: draft),
                   let token = ProcessInfo.processInfo.environment["AUDIOTRIM_SELECTION"] {
                    open(draft)
                    let value = token == "fixture" ? try SelectionCode(source: source,
                        range: ClipPreset.both.range(total: source.frames, rate: source.rate) ?? draft.selection)
                        .token(prefix: L.t("app.name")) : token
                    importCode(value)
                }
            }
            await recoverRecording()
            foreground()
        } catch {
            unavailable = !ready
            ready = true
            failure = MediaIO.map(error, fallback: .data)
            if unavailable {
                for item in incoming.flatMap(\.items) where item.access { item.url.stopAccessingSecurityScopedResource() }
                incoming.removeAll()
            }
        }
    }

    func receive(_ url: URL, kind: SourceKind = .audio, displayName: String? = nil) {
        if url.scheme?.lowercased() == "audiotrim" {
            pendingRecipeURL = url
            drain()
            return
        }
        receive([url], kind: kind, displayName: displayName)
    }

    private func incomingItem(_ url: URL, kind: SourceKind, displayName: String? = nil) -> Incoming {
        Incoming(url: url, kind: kind, displayName: displayName, access: url.startAccessingSecurityScopedResource())
    }

    private func receive(_ urls: [URL], kind: SourceKind = .audio, displayName: String? = nil,
                         merge: Bool = false, matchesCode: Bool = false, sharedFolder: URL? = nil) {
        guard !unavailable, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return }
        incoming.append(ImportBatch(items: urls.map { incomingItem($0, kind: kind, displayName: displayName) },
                                    merge: merge, multiple: urls.count > 1, matchesCode: matchesCode,
                                    sharedFolder: sharedFolder))
        drain()
    }

    private func drain() {
        guard ready, !unavailable, !working, !audio.recording, !preparingRecording,
              activity == nil, failure == nil, nextPanel == nil else { return }
        if let url = pendingRecipeURL {
            pendingRecipeURL = nil
            importRecipe(url.absoluteString)
            return
        }
        guard let first = incoming.first else { return }
        let isRecipe = first.items.count == 1 && first.items.first?.url.pathExtension.lowercased() == Recipe.fileExtension
        guard isRecipe || panel == nil || panel == .history
            || panel == .importSelection && first.merge == false
                && (first.matchesCode || first.items.first?.url.pathExtension.lowercased() == "audioclip")
        else { return }
        let batch = incoming.removeFirst()
        flushDraft()
        startOperation(.copy) { report in
            await self.importBatch(batch, progress: report)
        }
    }

    func select(_ picker: Picker, codeSource: Bool = false) {
        guard picker != .merge || Launch.freePeriod else { return }
        self.picker = picker
        importingCodeSource = codeSource
        if simulated && arguments.contains("-merge-fixture") && (picker == .merge || picker == .audio) {
            let fixtures = root.appendingPathComponent("fixtures")
            picked(.success([fixtures.appendingPathComponent("Opening.wav"), fixtures.appendingPathComponent("Interview.wav")]))
            return
        }
        pickerShown = true
    }

    func picked(_ result: Result<[URL], Error>) {
        defer { importingCodeSource = false }
        switch result {
        case .success(let urls):
            guard let first = urls.first else { return }
            if pickerAllowsMultiple {
                receive(urls, merge: picker == .merge)
            } else {
                receive([first], kind: picker == .video ? .video : .audio, matchesCode: importingCodeSource)
            }
        case .failure(let error):
            let cocoa = error as NSError
            if cocoa.domain != NSCocoaErrorDomain || cocoa.code != NSUserCancelledError { failure = .access }
        }
    }

    func open(_ item: Draft) {
        audio.stopPlayback()
        flushDraft()
        mergeClips = nil
        previewRequest = UUID()
        draft = item
        originalReviewRange = item.selection
        fromHistory = false
        viewingHistoricalSelection = false
        reviewRemoval = false
        undoMode = nil
        delivery = DeliveryOptions()
        deliveryFormat = .m4a
        sound = SoundOptions()
        peaks = nil
        waveFailed = false
        undo = nil
        playhead = nil
        loadWave()
    }

    func loadWave() {
        waveTask?.cancel()
        guard let item = draft, let source else { return }
        waveFailed = false
        waveTask = Task {
            let loaded = try? await library.wave(source)
            if !Task.isCancelled, draft?.id == item.id {
                peaks = loaded
                waveFailed = loaded == nil
            }
        }
    }

    func home() {
        previewRequest = UUID()
        let changed = source.map { asset in
            guard let draft, let originalReviewRange else { return false }
            if draft.removesMiddle == true {
                return (reviewRemoval || draft.selection != originalReviewRange) && draft.selection.excluding(from: asset) != nil
            }
            return draft.selection != originalReviewRange && draft.selection.count < asset.frames
        } ?? false
        originalReviewRange = nil
        flushDraft(coreAction: changed)
        audio.stopPlayback()
        waveTask?.cancel()
        draft = nil
        mergeClips = nil
        peaks = nil
        result = nil
        resultRecords = []
        resultListMilestone = nil
        resultBack = nil
    }

    private func importBatch(_ request: ImportBatch, progress: @escaping MediaProgress.Report) async {
        var batch = request
        var imported: [(draft: Draft, name: String)] = []
        var problem: ClipFailure?
        defer {
            if failedImport == nil {
                for item in batch.items where item.access { item.url.stopAccessingSecurityScopedResource() }
                removeSharedBatch(request)
            }
        }
        while !batch.items.isEmpty && !Task.isCancelled {
            let item = batch.items.removeFirst()
            do {
                let ext = item.url.pathExtension
                if ext.lowercased() == Recipe.fileExtension && !request.merge && !request.multiple {
                    let value = try await library.readRecipe(item.url, usingAccess: item.access)
                    try Task.checkCancellation()
                    acceptRecipe(value)
                    return
                }
                if ext.lowercased() == "audioclip" && !request.merge && !request.multiple {
                    let value = try await library.readSelection(item.url, usingAccess: item.access)
                    try Task.checkCancellation()
                    acceptCode(value, preferCurrent: false)
                    return
                }
                let type = UTType(filenameExtension: ext)
                let video = type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
                let kind: SourceKind = item.kind == .audio && video ? .video : item.kind
                let draft = try await library.importFile(item.url, kind: kind, displayName: item.displayName,
                                                         usingAccess: item.access, progress: progress)
                imported.append((draft, item.url.lastPathComponent))
                if kind == .recording { try? FileManager.default.removeItem(at: item.url) }
            } catch {
                if Task.isCancelled { break }
                let issue = MediaIO.map(error, fallback: .damaged)
                if issue == .storage || issue == .cloud {
                    batch.items.insert(incomingItem(item.url, kind: item.kind, displayName: item.displayName), at: 0)
                    failedImport = batch
                    problem = issue
                    break
                }
                problem = problem ?? issue
            }
        }
        await refresh()
        if request.merge && !imported.isEmpty {
            let sources = Dictionary(uniqueKeysWithValues: state.sources.map { ($0.id, $0) })
            let clips = imported.compactMap { item in
                sources[item.draft.sourceID].map {
                    let kept = item.draft.removesMiddle == true ? item.draft.selection.excluding(from: $0) : nil
                    return MergeClip(draftID: item.draft.id, source: $0, name: item.name, range: item.draft.selection, kept: kept)
                }
            }
            if mergeClips == nil {
                home()
                resetMerge()
            }
            if panel == .history { panel = nil }
            mergeClips?.append(contentsOf: clips)
        } else if let first = imported.first?.draft {
            if request.matchesCode, let code {
                codeSource = state.source(for: first).flatMap { code.matches($0) ? $0 : nil }
                if codeSource == nil { problem = .differentSource }
                if panel == nil { panel = .importSelection }
            } else if !request.multiple {
                open(first)
            } else if draft != nil || mergeClips != nil {
                home()
            }
        }
        failure = problem
    }

    private func removeSharedBatch(_ batch: ImportBatch) {
        if let folder = batch.sharedFolder { try? FileManager.default.removeItem(at: folder) }
    }

    func moveMergeClips(from: IndexSet, to: Int) {
        previewRequest = UUID()
        audio.stopPlayback()
        mergeClips?.move(fromOffsets: from, toOffset: to)
    }

    func removeMergeClip(_ clip: MergeClip) {
        previewRequest = UUID()
        audio.stopPlayback()
        mergeClips?.removeAll { $0.id == clip.id }
    }

    func resetMerge() {
        mergeGap = .none
        crossfade = 0
        mergeTransitionBefore = nil
        mergeTransitionChanged = false
        mergeClips = []
        deliveryFormat = .m4a
        delivery = DeliveryOptions()
        sound = SoundOptions()
    }

    func addMergeDrafts(_ items: [Draft]) {
        guard !items.isEmpty else { return }
        if mergeClips == nil { home(); resetMerge() }
        let clips = items.compactMap { draft -> MergeClip? in
            guard let source = state.source(for: draft) else { return nil }
            let kept = draft.removesMiddle == true ? draft.selection.excluding(from: source) : nil
            guard draft.removesMiddle != true || kept != nil else { return nil }
            return MergeClip(draftID: draft.id, source: source, name: source.title, range: draft.selection, kept: kept)
        }
        if clips.count != items.count { failure = .invalidRemoval }
        mergeClips?.append(contentsOf: clips)
        panel = nil
    }

    func transition(gap: MergeGap, fade: Double) {
        guard gap != mergeGap || fade != crossfade else { return }
        mergeTransitionBefore = (mergeGap, crossfade)
        mergeGap = gap
        crossfade = fade
        mergeTransitionChanged = true
        previewRequest = UUID()
        audio.stopPlayback()
    }

    func undoTransition() {
        guard let previous = mergeTransitionBefore else { return }
        mergeGap = previous.gap
        crossfade = previous.fade
        mergeTransitionBefore = nil
        mergeTransitionChanged = false
        previewRequest = UUID()
        audio.stopPlayback()
    }

    func preview(_ clip: MergeClip) {
        if let kept = clip.kept, !delivery.wholeTrack {
            renderPreview(kept.map { (clip.source, $0) }, key: clip.id.uuidString, length: 15, processed: true)
            return
        }
        let range = delivery.wholeTrack ? clip.source.audioFrames : clip.range
        Task {
            do {
                let url = await library.pcmURL(clip.source)
                guard mergeClips?.contains(where: { $0.id == clip.id }) == true, !working else { return }
                try audio.toggle(url, key: clip.id.uuidString, start: Double(range.start) / Double(clip.source.rate),
                                 end: Double(range.end) / Double(clip.source.rate))
            } catch { failure = .playback }
        }
    }

    private func refresh() async {
        let latest = await library.snapshot()
        state = latest
        availableRecords = await library.availableRecords()
    }

    private func update(_ apply: (inout Draft) -> Void) {
        guard var item = draft else { return }
        apply(&item)
        viewingHistoricalSelection = false
        item.updatedAt = Date()
        draft = item
        if let index = state.drafts.firstIndex(where: { $0.id == item.id }) { state.drafts[index] = item }
        saveTask?.cancel()
        saveTask = Task {
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
                try await library.save(item)
            } catch is CancellationError {} catch { failure = MediaIO.map(error, fallback: .data) }
        }
    }

    func flushDraft(coreAction: Bool = false) {
        saveTask?.cancel()
        guard let draft, !viewingHistoricalSelection else { return }
        Task {
            do {
                let progress = try await library.save(draft, coreAction: coreAction && !simulated)
                if let progress { state.progress.coreReviewProgress = progress }
            }
            catch { failure = MediaIO.map(error, fallback: .data) }
        }
    }

    func setRange(_ range: FrameRange, preset: ClipPreset? = nil, remember: Bool = true) {
        guard let source, let draft, range.isValid(total: source.frames, rate: source.rate) else { return }
        if range != draft.selection {
            previewRequest = UUID()
            if remember { captureUndo() }
            let cursor = selectionCursor
            audio.stopPlayback()
            playhead = cursor.map { range.clamped($0) }
        }
        update { item in
            item.selection = range
            item.preset = preset
        }
    }

    func captureUndo() {
        undo = draft?.selection
        undoMode = draft?.removesMiddle == true
    }

    func toggleRemoval() {
        guard let draft, let source else { return }
        let removing = draft.removesMiddle != true
        let minimum = FrameRange.minimum(total: source.frames, rate: source.rate)
        var selection = draft.selection
        if removing && selection == source.audioFrames {
            let length = max(minimum, source.frames / 3)
            let start = max(0, (source.frames - length) / 2)
            selection = FrameRange(start: start, end: start + length)
        }
        guard !removing || selection.excluding(from: source) != nil else { failure = .invalidRemoval; return }
        captureUndo()
        previewRequest = UUID()
        audio.stopPlayback()
        if removing { reviewRemoval = true }
        update { item in
            item.removesMiddle = removing
            item.preset = nil
            item.selection = selection
        }
    }

    func nudge(start: Bool, direction: Int64) {
        guard let draft, let source else { return }
        setRange(draft.selection.nudged(startEdge: start, direction: direction, source: source))
    }

    func undoRange() {
        guard let undo else { return }
        setRange(undo, remember: false)
        if let undoMode { update { $0.removesMiddle = undoMode } }
        self.undo = nil
        undoMode = nil
    }

    func preset(_ value: ClipPreset) {
        guard let source, let range = value.range(total: source.frames, rate: source.rate) else { return }
        setRange(range, preset: value)
    }

    func viewport(zoom: Double, center: Double) {
        let zoom = min(32, max(1, zoom))
        let half = 0.5 / zoom
        update {
            $0.zoom = zoom
            $0.center = min(1 - half, max(half, center))
        }
    }

    func reveal(_ frame: Int64) {
        guard let draft, let source else { return }
        viewport(zoom: draft.zoom, center: Double(frame) / Double(source.frames))
    }

    var selectionCursor: Int64? {
        guard let draft, let source else { return nil }
        return audio.position(for: "selection").map { draft.selection.clamped(Int64(($0 * Double(source.rate)).rounded())) }
            ?? playhead
    }

    func movePlayhead(_ frame: Int64) {
        guard let draft, let source else { return }
        let cursor = draft.selection.clamped(frame)
        playhead = cursor
        let rate = Double(source.rate)
        audio.seek(Double(cursor) / rate, key: "selection", end: Double(draft.selection.end) / rate)
    }

    func addCut(_ frame: Int64) -> CutIssue? {
        guard var draft, let source else { return .tooClose }
        if let issue = draft.insertCut(frame, source: source) { return issue }
        update { $0.cuts = draft.cuts }
        return nil
    }

    func removeCut(_ frame: Int64) {
        update { $0.cuts.removeAll { $0 == frame }; $0.chapterNames?[frame] = nil }
    }

    func chapter(_ name: String, at frame: Int64) {
        update { item in
            var names = item.chapterNames ?? [:]
            names[frame] = String(name.prefix(48))
            item.chapterNames = names
        }
    }

    func preview(range: FrameRange? = nil) {
        guard let source, let draft else { return }
        if range == nil && draft.removesMiddle == true { previewBoundary(); return }
        let selection = range ?? draft.selection
        if range == nil && hasProcessing {
            let span = min(selection.count, Int64(source.rate * 15))
            let start = min(playhead ?? selection.start, selection.end - span)
            renderPreview([(source, selection)], key: "selection.processed", start: Double(start - selection.start) / Double(source.rate),
                          length: Double(span) / Double(source.rate), processed: true)
            return
        }
        let key = range == nil ? "selection" : "segment.\(selection.start).\(selection.end)"
        Task {
            do {
                let url = await library.pcmURL(source)
                guard self.draft?.id == draft.id, self.draft?.selection == draft.selection,
                      !working, !audio.recording else { return }
                try audio.toggle(url, key: key,
                                 start: Double(selection.start) / Double(source.rate),
                                 end: Double(selection.end) / Double(source.rate),
                                 from: range == nil ? playhead.map { Double($0) / Double(source.rate) } : nil)
            } catch { failure = .playback }
        }
    }

    func preview(_ record: ExportRecord) {
        Task {
            do {
                let url = await library.exportURL(record)
                guard result?.id == record.id, !working, !audio.recording else { return }
                try audio.toggle(url, key: record.id.uuidString)
            }
            catch { failure = .playback }
        }
    }

    func startRecording() {
        guard !working, !preparingRecording, !audio.recording else { return }
        if microphoneDenied { failure = .microphone; return }
        preparingRecording = true
        Task {
            defer { preparingRecording = false; drain() }
            let folder = root.appendingPathComponent("Recordings", isDirectory: true)
            let file = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
            do {
                try await Task.detached { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }.value
                try await audio.startRecording(at: file, simulated: simulated)
                panel = .recording
            } catch { failure = MediaIO.map(error, fallback: .recording) }
        }
    }

    func stopRecording() {
        guard let url = audio.stopRecording(simulated: simulated) else { return }
        panel = nil
        Task {
            do {
                if simulated { try await makeFixture(url, seconds: 2.2) }
                let title = L.t("recording.name") + " " + Date().formatted(.dateTime.month().day().hour().minute()) + ".wav"
                receive(url, kind: .recording, displayName: title.replacingOccurrences(of: "/", with: "-"))
            } catch { failure = .recording }
        }
    }

    private func recoverRecording() async {
        guard !simulated else { return }
        let folder = root.appendingPathComponent("Recordings", isDirectory: true)
        let recovered = await Task.detached {
            let candidates = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            return candidates.filter { $0.pathExtension == "wav" && RecordingRecovery.isPlayable($0) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }.value
        for url in recovered {
            receive(url, kind: .recording, displayName: L.t("recording.recovered") + ".wav")
        }
    }

    func export(_ format: ExportFormat, selected: [Draft]? = nil, segments: [FrameRange]? = nil) {
        guard !working else { return }
        if mergeClips != nil { exportMerge(format: format); return }
        guard availableFormats.contains(format) else { failure = .encoder; return }
        let kind: JobKind = selected != nil ? .batch : (segments != nil ? .split : .single)
        let items = selected ?? (draft.map { [$0] } ?? [])
        guard (1...10).contains(items.count) else { return }
        var specs: [ExportSpec] = []
        for item in items {
            guard let source = state.source(for: item) else { failure = .data; return }
            let whole = segments == nil && delivery.wholeTrack
            let removes = !whole && segments == nil && item.removesMiddle == true
            let kept = removes ? item.selection.excluding(from: source) : nil
            if removes && kept == nil { failure = .invalidRemoval; return }
            for original in segments ?? [whole ? source.audioFrames : item.selection] {
                var range = original
                var retained = kept
                if format == .m4r, var frames = delivery.ringtoneFrames(rate: source.rate) {
                    if let kept {
                        retained = kept.compactMap { part in
                            let length = min(frames, part.count)
                            frames -= length
                            return length > 0 ? .init(start: part.start, end: part.start + length) : nil
                        }
                    } else {
                        range.end = min(range.end, range.start + frames)
                    }
                }
                let count = retained?.reduce(0) { $0 + $1.count } ?? range.count
                if format == .m4r, Double(count) / Double(source.rate) > 30.001, kind == .single {
                    failure = .ringtoneLength
                    return
                }
                specs.append(ExportSpec(draftID: item.id, sourceID: item.sourceID, selection: range, format: format,
                                        delivery: delivery == DeliveryOptions() ? nil : delivery,
                                        sound: sound == SoundOptions() ? nil : sound, kept: retained,
                                        chapter: segments == nil ? nil : item.chapterNames?[original.start]))
            }
        }
        enqueue(specs, kind: kind)
    }

    func exportMerge(format: ExportFormat = .m4a) {
        guard Launch.freePeriod, let clips = mergeClips, clips.count >= 2, let first = clips.first else { return }
        guard availableFormats.contains(format) else { failure = .encoder; return }
        let groups = clips.map { clip in delivery.wholeTrack ? [clip.source.audioFrames] : clip.ranges }
        let ids = zip(clips, groups).flatMap { clip, ranges in ranges.map { _ in clip.source.id } }
        let merge = MergeSpec(sourceIDs: ids, gap: mergeGap, ranges: groups.flatMap { $0 },
                              groupLengths: groups.map(\.count), crossfade: crossfade > 0 ? crossfade : nil)
        let spec = ExportSpec(draftID: first.draftID, sourceID: first.source.id, selection: first.range,
                              format: format, merge: merge, delivery: delivery == DeliveryOptions() ? nil : delivery,
                              sound: sound == SoundOptions() ? nil : sound)
        enqueue([spec], kind: .merge)
    }

    private func enqueue(_ specs: [ExportSpec], kind: JobKind, replacing: [UUID] = []) {
        performExport { report in
            let job = try await self.library.enqueue(specs, kind: kind, replacing: replacing)
            try await self.finish(jobID: job.id, kind: kind, progress: report)
        }
    }

    func revise(_ item: ExportItem, from batch: UUID? = nil) { revise([item], from: batch) }

    func revise(_ items: [ExportItem], from batch: UUID? = nil) {
        guard let first = items.first else { return }
        revisions = items
        revisionBatch = batch
        delivery = first.spec.delivery ?? DeliveryOptions()
        deliveryFormat = first.spec.format
        show(.revise)
    }

    func submitRevision(format: ExportFormat? = nil, options: DeliveryOptions? = nil) {
        guard !revisions.isEmpty else { return }
        let format = format ?? deliveryFormat
        guard availableFormats.contains(format) else { failure = .encoder; return }
        let specs = revisions.map { item in
            var spec = item.spec
            spec.format = format
            spec.delivery = options ?? delivery
            return spec
        }
        enqueue(specs, kind: specs.count == 1 ? .single : .batch, replacing: revisions.map { $0.replaces ?? $0.id })
    }

    func openOriginal(_ record: ExportRecord) {
        guard var original = state.drafts.first(where: { $0.id == record.spec.draftID }) else { failure = .data; return }
        if let merge = record.spec.merge {
            let known = Dictionary(uniqueKeysWithValues: state.sources.map { ($0.id, $0) })
            let groups = merge.groupLengths ?? merge.sourceIDs.map { _ in 1 }
            var offset = 0
            let clips = groups.compactMap { count -> MergeClip? in
                defer { offset += count }
                guard count > 0, merge.sourceIDs.indices.contains(offset),
                      let source = known[merge.sourceIDs[offset]] else { return nil }
                let owner = state.drafts.first { $0.sourceID == source.id }?.id ?? original.id
                let ranges = merge.ranges.map { Array($0.dropFirst(offset).prefix(count)) } ?? [source.audioFrames]
                guard let range = ranges.first else { return nil }
                return MergeClip(draftID: owner, source: source, name: source.title,
                                 range: range, kept: ranges.count > 1 ? ranges : nil)
            }
            home()
            resetMerge()
            mergeClips = clips
            mergeGap = merge.gap
            crossfade = merge.crossfade ?? 0
        } else {
            original.selection = record.spec.selection
            original.removesMiddle = record.spec.kept != nil
            original.preset = nil
            open(original)
            draft = original
            viewingHistoricalSelection = true
            fromHistory = true
        }
        deliveryFormat = record.spec.format
        delivery = record.spec.delivery ?? DeliveryOptions()
        sound = record.spec.sound ?? SoundOptions(fadeIn: record.spec.fade ?? 0, fadeOut: record.spec.fade ?? 0)
        panel = nil
    }

    func startBatch() {
        batchExportSelection = []
        show(.batch)
    }

    func retry(_ job: ExportJob, item: ExportItem? = nil) {
        performExport { report in
            try await self.finish(jobID: job.id, kind: job.kind, itemID: item?.id, progress: report)
        }
    }

    func rebuild(_ record: ExportRecord) {
        performExport { report in
            let value = try await self.library.rebuild(record, progress: report)
            await self.refresh()
            await self.present(value)
        }
    }

    private func startOperation(_ stage: MediaProgress.Stage,
                                body: @escaping @MainActor (@escaping MediaProgress.Report) async -> Void) {
        let (events, continuation) = AsyncStream<MediaProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        progress = .init(stage: stage)
        working = true
        let updates = Task { [weak self] in
            for await value in events {
                guard let self, !Task.isCancelled else { return }
                let percent = value.fraction.map { Int($0 * 100) }
                if self.progress?.stage == value.stage && self.progress?.item == value.item && self.progress?.fraction.map({ Int($0 * 100) }) == percent {
                    continue
                }
                self.progress = value
            }
        }
        operation = Task {
            defer {
                updates.cancel()
                continuation.finish()
                progress = nil
                cancelling = false
                operation = nil
                working = false
                drain()
            }
            await body { value in _ = continuation.yield(value) }
        }
    }

    func cancelOperation() {
        guard let operation, !cancelling else { return }
        cancelling = true
        operation.cancel()
    }

    private func performExport(_ body: @escaping @MainActor (@escaping MediaProgress.Report) async throws -> Void) {
        guard !working else { return }
        flushDraft()
        audio.stopPlayback()
        startOperation(.export) { [self] report in
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AudioTrim export") { [weak self] in
                Task { @MainActor in
                    self?.cancelOperation()
                    self?.endBackgroundTask()
                }
            }
            defer { endBackgroundTask() }
            do { try await body(report) }
            catch {
                await refresh()
                if !Task.isCancelled { failure = MediaIO.map(error, fallback: .export) }
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func finish(jobID: UUID, kind: JobKind, itemID: UUID? = nil,
                        progress: @escaping MediaProgress.Report) async throws {
        let outcome = try await library.run(jobID, only: itemID, progress: progress)
        await refresh()
        let pending = state.jobs.first { $0.id == jobID }
        let revisedBatch = revisionBatch
        revisionBatch = nil
        if let revisedBatch, pending == nil, !outcome.records.isEmpty,
           outcome.records.allSatisfy({ $0.deliveryIssue == nil }) {
            if let batch = (state.batches ?? []).first(where: { $0.id == revisedBatch }) {
                showBatch(batch)
                return
            }
            if state.jobs.contains(where: { $0.id == revisedBatch }) {
                show(.tasks)
                return
            }
        }
        if pending == nil, outcome.records.count == 1, let item = outcome.records.first {
            await present(item, milestone: outcome.milestone)
        } else if pending != nil || outcome.records.isEmpty {
            show(.tasks)
            if !Task.isCancelled && (kind == .single || kind == .merge) {
                failure = pending?.items.first?.failure ?? .paused
            }
        } else {
            audio.stopPlayback()
            resultListMilestone = outcome.milestone
            resultRecords = outcome.records
            show(.results)
        }
    }

    func present(_ record: ExportRecord, milestone: Milestone? = nil, returningTo: Panel? = nil) async {
        audio.stopPlayback()
        result = record
        resultBack = returningTo
        self.milestone = milestone
        resultPeaks = nil
        if record.spec.merge == nil, let asset = resultSource {
            if asset.id == source?.id, let peaks { resultPeaks = peaks }
            else { resultPeaks = try? await library.wave(asset) }
        }
        show(.result)
    }

    func shareAudio(_ records: [ExportRecord]) {
        guard !records.isEmpty, activity == nil, !attachingShare else { return }
        attachingShare = true
        audio.stopPlayback()
        Task {
            defer { attachingShare = false }
            var urls: [URL] = []
            for record in records {
                guard await library.available(record) else { failure = .access; return }
                urls.append(await library.exportURL(record))
            }
            guard activity == nil else { return }
            activity = Activity(urls: urls)
        }
    }

    func shareCard(_ data: Data, topic: String? = nil) {
        shareTemporary(data, name: L.t("card.filename") + ".png", text: shareText(topic ?? ""))
    }

    func recommend() {
        if let url = ShareArtwork.storeURL {
            activity = Activity(urls: [url])
        } else { notice = L.t("card.storePending") }
    }

    func hideMilestone() {
        if resultBack == .results { resultListMilestone = nil }
        milestone = nil
    }

    func shareSelection() {
        guard let draft, let source else { return }
        do {
            let data = try SelectionCode(source: source, range: draft.selection).encoded()
            shareTemporary(data, name: "AudioTrim.audioclip")
        } catch { failure = .badCode }
    }

    private func shareTemporary(_ data: Data, name: String, text: String? = nil) {
        guard activity == nil, !attachingShare else { return }
        attachingShare = true
        Task {
            defer { attachingShare = false }
            do {
                let location = cache.appendingPathComponent("Shared", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
                try await Task.detached {
                    try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: location, options: .atomic)
                }.value
                activity = Activity(urls: [location], text: text)
            } catch { failure = MediaIO.map(error, fallback: .storage) }
        }
    }

    func copyCode() {
        guard let draft, let source else { return }
        do {
            let value = try SelectionCode(source: source, range: draft.selection).token(prefix: L.t("app.name"))
            UIPasteboard.general.string = L.t("code.instructions") + "\n" + value
            notice = L.t("code.copied")
        } catch { failure = .badCode }
    }

    func importCode(_ text: String) {
        do { acceptCode(try SelectionCode.decode(token: text), preferCurrent: true) }
        catch { failure = .badCode }
    }

    private func acceptCode(_ value: SelectionCode, preferCurrent: Bool) {
        code = value
        if preferCurrent, let source {
            codeSource = value.matches(source) ? source : nil
            if codeSource == nil { failure = .differentSource }
        } else {
            codeSource = state.sources.first { value.matches($0) }
        }
        show(.importSelection)
    }

    func clearCode() { code = nil; codeSource = nil }

    func applyCode() {
        guard let code, let source = codeSource, !working else { return }
        let priorDraft = draft
        working = true
        Task {
            defer { working = false; drain() }
            do {
                let copy = try await library.apply(code, to: source.id)
                await refresh()
                open(copy)
                undo = priorDraft?.sourceID == source.id ? priorDraft?.selection : source.audioFrames
                clearCode()
                panel = nil
            } catch { failure = MediaIO.map(error, fallback: .badCode) }
        }
    }

    func loadStorage() async {
        var sizes: [UUID: Int64] = [:]
        for source in state.sources { sizes[source.id] = await library.sourceBytes(source) }
        sourceSizes = sizes
    }

    func delete(_ record: ExportRecord) {
        audio.stopPlayback()
        Task {
            do { try await library.deleteFile(record); await refresh() }
            catch { failure = MediaIO.map(error, fallback: .data) }
        }
    }

    func delete(_ item: Draft) {
        audio.stopPlayback()
        Task {
            do {
                try await library.deleteDraft(item)
                if draft?.id == item.id { home() }
                await refresh()
                await loadStorage()
            } catch { failure = MediaIO.map(error, fallback: .data) }
        }
    }

    func show(_ target: Panel) {
        previewRequest = UUID()
        if target == panel { return }
        if panel != nil {
            nextPanel = target
            panel = nil
        } else { panel = target }
    }

    func dismissed() {
        if let next = nextPanel {
            nextPanel = nil
            panel = next
        } else {
            previewRequest = UUID()
            audio.stopPlayback()
            drain()
        }
    }

    func activityEnded() {
        let shared = cache.appendingPathComponent("Shared", isDirectory: true).standardizedFileURL.path + "/"
        for url in activity?.urls ?? [] where url.isFileURL && url.standardizedFileURL.path.hasPrefix(shared) {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        activity = nil
        drain()
    }

    func failureDismissed() {
        if let failedImport {
            for item in failedImport.items where item.access { item.url.stopAccessingSecurityScopedResource() }
            removeSharedBatch(failedImport)
            self.failedImport = nil
        }
        failure = nil
        drain()
    }

    var canRetryImport: Bool { failedImport != nil }

    func retryImport() {
        guard let batch = failedImport else { return }
        failedImport = nil
        failure = nil
        incoming.insert(batch, at: 0)
        drain()
    }

    func foreground() {
        if !simulated, !unavailable {
            for (folder, urls) in ShareInbox.pending() where Launch.freePeriod || urls.count == 1 {
                if queuedShares.insert(folder).inserted {
                    receive(urls, sharedFolder: folder)
                }
            }
        }
        drain()
    }

    var canConsiderReview: Bool {
        guard idleHome, state.progress.eligibleForReview(version: CoreReview.version) else { return false }
        #if DEBUG
        if testReview { return true }
        #endif
        return !simulated && CoreReview.canRequest
    }

    func considerReview(_ request: () -> Void) async {
        guard canConsiderReview else { return }
        #if DEBUG
        if testReview {
            debugReviewCount += 1
        } else if !CoreReview.attempt(request) {
            return
        }
        #else
        guard CoreReview.attempt(request) else { return }
        #endif
        _ = state.progress.claimReview(version: CoreReview.version)
        try? await library.markReviewRequested(version: CoreReview.version)
    }

    func stopForInterruption() {
        audio.sessionInterrupted(true)
        if audio.recording { stopRecording() }
    }

    private func makeFixture(_ url: URL, seconds: Double = 48.2) async throws {
        try await Task.detached { try MediaFixture.make(url, seconds: seconds) }.value
    }

    #if DEBUG
    private func preparePartialExportFixture() async throws {
        let fixtures = root.appendingPathComponent("fixtures")
        var specs: [ExportSpec] = []
        for (name, seconds) in [("Opening.wav", 1.0), ("Interview.wav", 2.0)] {
            let url = fixtures.appendingPathComponent(name)
            try await makeFixture(url, seconds: seconds)
            let draft = try await library.importFile(url, kind: .audio)
            specs.append(ExportSpec(draftID: draft.id, sourceID: draft.sourceID, selection: draft.selection, format: .wav))
        }
        let snapshot = await library.snapshot()
        guard let source = snapshot.sources.last else { throw ClipFailure.data }
        let pcm = await library.pcmURL(source)
        let held = fixtures.appendingPathComponent("held.caf")
        try FileManager.default.moveItem(at: pcm, to: held)
        defer { try? FileManager.default.moveItem(at: held, to: pcm) }
        let job = try await library.enqueue(specs, kind: .batch)
        _ = try await library.run(job.id)
    }
    #endif
}


@MainActor
extension ClipController {
    var hasProcessing: Bool { sound != SoundOptions() || delivery.channels != 0 || delivery.rate != 0 }

    func previewBoundary(end: Bool = false) {
        guard let draft, let source else { return }
        let range = draft.selection
        let second = Int64(source.rate)
        if draft.removesMiddle == true {
            guard let remaining = range.excluding(from: source) else { failure = .invalidRemoval; return }
            let samples = remaining.map { candidate in
                candidate.end == range.start
                    ? FrameRange(start: max(candidate.start, candidate.end - second), end: candidate.end)
                    : FrameRange(start: candidate.start, end: min(candidate.end, candidate.start + second))
            }
            renderPreview(samples.map { (source, $0) }, key: "boundary.remove", loop: true, processed: true)
        } else {
            let frame = end ? range.end : range.start
            let sample = FrameRange(start: max(0, frame - second / 2), end: min(source.frames, frame + second / 2))
            renderPreview([(source, sample)], key: end ? "boundary.end" : "boundary.start", loop: true)
        }
    }

    func previewOriginal() { previewComparison(processed: false) }

    func previewProcessed() { previewComparison(processed: true) }

    func previewOriginal(_ record: ExportRecord) {
        guard let source = resultSource, record.spec.merge == nil else { return }
        renderPreview(record.spec.ranges.map { (source, $0) }, key: "result.originalAudio", length: 15)
    }

    private func previewComparison(processed: Bool) {
        guard let draft, let source else { return }
        let ranges = delivery.wholeTrack ? [source.audioFrames]
            : (draft.removesMiddle == true ? draft.selection.excluding(from: source) : [draft.selection])
        guard let ranges else { failure = .invalidRemoval; return }
        renderPreview(ranges.map { (source, $0) }, key: processed ? "selection.processed" : "selection.original",
                      length: 15, processed: processed)
    }

    func previewJoint(_ index: Int) {
        guard let clips = mergeClips, index >= 0, index + 1 < clips.count else { return }
        let first = clips[index]
        let second = clips[index + 1]
        let a = delivery.wholeTrack ? first.source.audioFrames : first.ranges.last ?? first.range
        let b = delivery.wholeTrack ? second.source.audioFrames : second.ranges.first ?? second.range
        let left = FrameRange(start: max(a.start, a.end - Int64(first.source.rate)), end: a.end)
        let right = FrameRange(start: b.start, end: min(b.end, b.start + Int64(second.source.rate)))
        let plan = MediaIO.RenderPlan(parts: [
            .init(source: first.source, url: root, range: a),
            .init(source: second.source, url: root, range: b)
        ], rate: 48000, channels: 2, gap: mergeGap.seconds, fade: crossfade)
        let frames = Double(plan.transitions.first ?? 0) / 48000
        renderPreview([(first.source, left), (second.source, right)], key: "joint.\(index)",
                      loop: true, gap: mergeGap.seconds, fade: frames, processed: true)
    }

    private func renderPreview(_ inputs: [(SourceAsset, FrameRange)], key: String, loop: Bool = false,
                               gap: Double = 0, fade: Double = 0, start: Double? = nil, length: Double? = nil,
                               processed: Bool = false) {
        guard !working, !audio.recording, let first = inputs.first else { return }
        if audio.playing == key { audio.stopPlayback(); return }
        audio.stopPlayback()
        let request = UUID()
        previewRequest = request
        let format = deliveryFormat
        let options = processed ? delivery : DeliveryOptions()
        let sound = processed ? sound : SoundOptions()
        let rate = options.rate(for: first.0.rate, format: format)
        let channels = options.channelCount(inputs.map { $0.0.channels }.max() ?? first.0.channels)
        Task {
            let url = cache.appendingPathComponent("Preview-\(request).wav")
            do {
                var parts: [MediaIO.RenderPart] = []
                let gainOffset = Int64(((start ?? 0) * Double(rate)).rounded())
                let gainTotal = length.map { _ in inputs.reduce(Int64.zero) { total, input in
                    total + Int64((Double(input.1.count) * Double(rate) / Double(input.0.rate)).rounded())
                } }
                var remaining = length ?? Double.infinity
                for (source, range) in inputs {
                    guard remaining > 0 else { break }
                    var window = range
                    if length != nil {
                        if inputs.count == 1 { window.start += Int64(((start ?? 0) * Double(source.rate)).rounded()) }
                        window.end = min(window.end, window.start + Int64((remaining * Double(source.rate)).rounded()))
                        remaining -= Double(window.count) / Double(source.rate)
                    }
                    if window.count > 0 {
                        parts.append(.init(source: source, url: await library.pcmURL(source), range: window))
                    }
                }
                let plan = MediaIO.RenderPlan(parts: parts, rate: rate, channels: channels, gap: gap, fade: fade)
                try await library.preview(plan, sound: sound, at: url, gainOffset: gainOffset, gainTotal: gainTotal)
                guard previewRequest == request, !working, !audio.recording else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                if let playbackFile { try? FileManager.default.removeItem(at: playbackFile) }
                playbackFile = url
                try audio.toggle(url, key: key, loop: loop)
            } catch {
                try? FileManager.default.removeItem(at: url)
                if previewRequest == request { failure = MediaIO.map(error, fallback: .playback) }
            }
        }
    }

    var savedRecipes: [SavedRecipe] {
        (state.presets ?? []).filter { recipeFilter == nil || $0.recipe.kind == recipeFilter }
    }

    func browseRecipes(_ kind: RecipeKind? = nil, returningTo: Panel? = nil) {
        recipeFilter = kind
        recipeReturn = returningTo
        show(.recipes)
    }

    func createRecipe(_ recipe: Recipe, imported: Bool = false) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false; drain() }
            do {
                _ = try await library.addRecipe(recipe)
                await refresh()
                if imported {
                    pendingRecipe = nil
                    recipeFilter = nil
                }
                show(.recipes)
            } catch { failure = MediaIO.map(error, fallback: .badCode) }
        }
    }

    func removeRecipe(_ entry: SavedRecipe) {
        Task {
            do { try await library.deleteRecipe(entry); await refresh() }
            catch { failure = MediaIO.map(error, fallback: .data) }
        }
    }

    func applyRecipe(_ recipe: Recipe) {
        if let trim = recipe.trim {
            guard let source else { return }
            guard let range = trim.range(in: source) else { failure = .invalidRemoval; return }
            captureUndo()
            setRange(range, remember: false)
            if draft?.removesMiddle == true { update { $0.removesMiddle = false } }
            panel = nil
        } else if let format = recipe.format, let options = recipe.delivery {
            if recipeReturn == .revise { submitRevision(format: format, options: options); return }
            deliveryFormat = format
            delivery = options
            if let target = recipeReturn { show(target) }
            else { panel = nil; notice = L.t("recipe.applied") }
        }
    }

    func beginRecipeImport() {
        pendingRecipe = nil
        show(.importRecipe)
    }

    func importRecipe(_ token: String) {
        do { acceptRecipe(try Recipe.decode(text: token)) }
        catch { failure = MediaIO.map(error, fallback: .badCode) }
    }

    private func acceptRecipe(_ recipe: Recipe) {
        pendingRecipe = recipe
        show(.importRecipe)
    }

    func importLocalMusic(_ url: URL, name: String) {
        if url.isFileURL { receive(url, displayName: name); return }
        guard !working else { return }
        startOperation(.decode) { report in
            let destination = self.cache.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
            defer { try? FileManager.default.removeItem(at: destination) }
            do {
                try await MediaIO.copyLocalMusic(url, to: destination)
                let draft = try await self.library.importFile(destination, kind: .audio, displayName: name, progress: report)
                await self.refresh()
                self.open(draft)
            } catch {
                if !Task.isCancelled { self.failure = MediaIO.map(error, fallback: .decoder) }
            }
        }
    }

    func shareText(_ text: String) -> String {
        [text, ShareArtwork.storeURL?.absoluteString ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func shareRecipe(_ recipe: Recipe, codeOnly: Bool = false) {
        do {
            let text = shareText(try recipe.token() + "\n" + L.t("recipe.topics"))
            if codeOnly {
                guard activity == nil, !attachingShare else { return }
                activity = Activity(urls: [], text: text)
            } else {
                shareTemporary(try recipe.encoded(), name: "AudioTrim." + Recipe.fileExtension, text: text)
            }
        } catch { failure = MediaIO.map(error, fallback: .badCode) }
    }

    func shareRecipeSample(_ recipe: Recipe) {
        guard activity == nil, !attachingShare else { return }
        attachingShare = true
        Task {
            defer { attachingShare = false }
            let folder = cache.appendingPathComponent("Shared/\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let spoken = folder.appendingPathComponent("sample-voice.caf")
                let rendered = await RecipeVoice().render(to: spoken)
                let url = try await Task.detached {
                    let raw = rendered ? spoken : folder.appendingPathComponent("sample-source.wav")
                    defer {
                        try? FileManager.default.removeItem(at: spoken)
                        try? FileManager.default.removeItem(at: raw)
                    }
                    if !rendered { try MediaFixture.make(raw, seconds: 48.2) }
                    let file = try AVAudioFile(forReading: raw)
                    let source = SourceAsset(id: UUID(), originalName: "Sample", storedName: "", kind: .audio,
                                             hash: "", trackIndex: 0, rate: Int(file.fileFormat.sampleRate),
                                             channels: Int(file.fileFormat.channelCount), frames: file.length, bytes: 0)
                    let example = recipe.trim?.range(in: source) ?? source.audioFrames
                    let limit = recipe.delivery?.targetSeconds ?? 0
                    let seconds = limit > 0 ? min(10, limit) : 10
                    let range = FrameRange(start: example.start, end: min(example.end, example.start + Int64(seconds * Double(source.rate))))
                    let requested = recipe.format ?? .wav
                    let format = MediaIO.encoderAvailable(requested) ? requested : .wav
                    let output = folder.appendingPathComponent("AudioTrim-Sample").appendingPathExtension(format.ext)
                    let delivery = recipe.delivery ?? DeliveryOptions()
                    let sampleRate = [44100, 48000].contains(source.rate) ? source.rate : 48000
                    let plan = MediaIO.RenderPlan(parts: [.init(source: source, url: raw, range: range)],
                        rate: delivery.rate(for: sampleRate, format: format), channels: delivery.channelCount(source.channels))
                    try MediaIO.render(plan, format: format, delivery: delivery, sound: SoundOptions(), to: output)
                    return output
                }.value
                activity = Activity(urls: [url], text: shareText(L.t("recipe.topics")))
            } catch { failure = MediaIO.map(error, fallback: .export) }
        }
    }

    var mergeDuration: Double? {
        guard let clips = mergeClips, let first = clips.first else { return nil }
        let rate = delivery.rate(for: first.source.rate, format: deliveryFormat)
        let groups = clips.map { clip in
            (delivery.wholeTrack ? [clip.source.audioFrames] : clip.ranges).map {
                MediaIO.RenderPart(source: clip.source, url: root, range: $0)
            }
        }
        return MediaIO.RenderPlan(parts: groups.flatMap { $0 }, rate: rate, channels: first.source.channels,
                                  gap: mergeGap.seconds, fade: crossfade, groupLengths: groups.map(\.count),
                                  frameLimit: deliveryFormat == .m4r ? delivery.ringtoneFrames(rate: rate) : nil).seconds
    }

    var revisionSeconds: Double? {
        guard let spec = revision?.spec,
              let source = state.sources.first(where: { $0.id == spec.sourceID }) else { return nil }
        if let merge = spec.merge {
            let sources = merge.sourceIDs.compactMap { id in state.sources.first { $0.id == id } }
            let ranges = merge.ranges ?? sources.map(\.audioFrames)
            let parts = zip(sources, ranges).map { MediaIO.RenderPart(source: $0, url: root, range: $1) }
            return MediaIO.RenderPlan(parts: parts, rate: source.rate, channels: source.channels, gap: merge.gap.seconds,
                                      fade: merge.crossfade ?? 0, groupLengths: merge.groupLengths).seconds
        }
        return spec.expectedSeconds(rate: source.rate)
    }

    func batchID(containing item: UUID) -> UUID? {
        ((state.batches ?? []) + state.jobs).first { job in job.items.contains { $0.id == item } }?.id
    }

    func records(for batch: ExportJob) -> [ExportRecord] {
        let records = Dictionary(uniqueKeysWithValues: state.records.filter { availableRecords.contains($0.id) }.map { ($0.id, $0) })
        return batch.items.compactMap { records[$0.id] }
    }

    var unlockedMilestones: [Milestone] { state.progress.unlocked }

    func showMilestone(_ value: Milestone) {
        result = nil
        milestone = value
        show(.card)
    }

    func showBatch(_ batch: ExportJob) {
        resultRecords = records(for: batch)
        resultListMilestone = nil
        show(.results)
    }

    func showRingtoneCard() {
        show(.ringtoneCard)
    }

    func searchRecords(_ query: String) -> [ExportRecord] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return state.records.filter { record in
            let source = state.sources.first { $0.id == record.spec.sourceID }
            let date = record.createdAt.formatted(.dateTime.year().month(.wide))
            let parts = Calendar.current.dateComponents([.year, .month], from: record.createdAt)
            let iso = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            let labels = [record.fileName, source?.title ?? "", record.spec.format.title, record.spec.format.codec, date, iso]
            return terms.allSatisfy { term in labels.contains { $0.localizedStandardContains(String(term)) } }
        }.sorted { $0.createdAt > $1.createdAt }
    }
}
