import AVFoundation
import StoreKit
import SwiftUI
import UIKit
import VisionKit

@MainActor
struct ClipPanel: View {
    let panel: ClipController.Panel
    @ObservedObject var model: ClipController
    @ObservedObject var audio: LocalAudio
    @Environment(\.requestReview) private var requestReview
    @State private var start = ""
    @State private var end = ""
    @State private var token = ""
    @State private var cut: Double = 0
    @State private var batch: Set<UUID> = []
    @State private var search = ""
    @State private var recipeName = ""
    @State private var relative = RelativeTrim()
    @State private var selectedChapter: FrameRange?
    @State private var chapterName = ""
    @State private var recipeCard: Recipe?
    @State private var recipeToDelete: SavedRecipe?
    @State private var canScan = false

    @State private var toDelete: Draft?
    @State private var fileToDelete: ExportRecord?
    @State private var timeIssue: TimeEntryIssue?
    @State private var cutIssue: CutIssue?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let destination = backPanel {

                    Button {
                        if panel == .result { audio.stopPlayback() }
                        model.show(destination)
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(L.t("results.back"))
                    .accessibilityIdentifier(panel.rawValue + ".back")
                }
                Text(L.t(title))
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(panel.rawValue + ".title")
                if panel != .recording {
                    Button {
                        if panel == .importSelection { model.clearCode() }
                        model.panel = nil
                    } label: {
                        Text(L.t("common.close")).frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier(panel.rawValue + ".close")
                    .disabled(model.working)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) { content }
                    .frame(maxWidth: 570, alignment: .leading)
                    .padding(20)
                    .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(model.working)
            if (panel == .card || panel == .ringtoneCard), let artwork {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { cardActions(artwork) }
                    VStack(spacing: 8) { cardActions(artwork) }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }
            if model.working { OperationStatus(model: model).padding(12) }
            if let message = model.notice {
                Text(message).font(.footnote).foregroundStyle(.secondary)
                    .padding(10)
                    .task(id: message) {
                        do { try await Task.sleep(nanoseconds: 2_200_000_000) } catch { return }
                        if model.notice == message { model.notice = nil }
                    }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(panel.rawValue + "-screen")
        .background(ClipTheme.paper.ignoresSafeArea())
        .tint(ClipTheme.accent)
        .interactiveDismissDisabled(panel == .recording || model.working)
        .modifier(FailureAlert(model: model, presented: true))
        .fileImporter(isPresented: Binding(get: { (panel == .importSelection || panel == .importRecipe) && model.pickerShown },
                                           set: { if panel == .importSelection || panel == .importRecipe { model.pickerShown = $0 } }),
                      allowedContentTypes: model.selectedTypes, allowsMultipleSelection: false, onCompletion: model.picked)
        .task {
            if let draft = model.draft, let source = model.source {
                start = ClipClock.display(draft.selection.start, rate: source.rate)
                end = ClipClock.display(draft.selection.end, rate: source.rate)
                cut = Double(model.selectionCursor ?? (draft.selection.start + draft.selection.count / 2))
            }
            if panel == .storage { await model.loadStorage() }
        }
        .onDisappear { if panel == .importSelection && model.panel != .importSelection { model.clearCode() } }
    }

    private var backPanel: ClipController.Panel? {
        switch panel {
        case .card: return model.result == nil ? .milestones : .result
        case .ringtoneCard: return .result
        case .result: return model.resultBack
        case .makeTrim, .makeDelivery, .importRecipe: return .recipes
        case .scanRecipe: return .importRecipe
        default: return nil
        }
    }

    private var title: String {
        switch panel {
        case .settings: return "settings.title"
        case .storage: return "storage.title"
        case .recording: return "recording.active"
        case .time: return "time.title"
        case .format: return "export.format"
        case .split: return "split.title"
        case .batch: return "home.batch"
        case .tasks: return "jobs.title"
        case .result: return "result.title"
        case .results: return "results.title"
        case .history: return "history.title"
        case .card: return "card.title"
        case .shareSelection: return "code.share"
        case .importSelection: return "code.import"
        case .privacy: return "privacy.title"
        case .music: return "home.music"
        case .catalog: return "catalog.title"
        case .recipes: return "recipe.library"
        case .makeTrim: return "recipe.trim"
        case .makeDelivery: return "recipe.delivery"
        case .importRecipe: return "recipe.import"
        case .scanRecipe: return "recipe.scan"
        case .mergeDrafts: return "merge.drafts"
        case .revise: return "delivery.revise"
        case .milestones: return "milestone.history"
        case .ringtoneCard: return "ringtone.card"
        }
    }

    @ViewBuilder private var content: some View {
        switch panel {
        case .settings: settings
        case .storage: storage
        case .recording: recording
        case .time: time
        case .format: formats
        case .split: split
        case .batch: batches
        case .tasks: jobs
        case .history: history
        case .result: result
        case .results: results
        case .card: card
        case .shareSelection: shareSelection
        case .importSelection: importSelection
        case .privacy: Text(L.t("privacy.body")).font(.body)
        case .music: music
        case .catalog: catalog
        case .recipes: recipes
        case .makeTrim: makeTrim
        case .makeDelivery: makeDelivery
        case .importRecipe: importRecipe
        case .scanRecipe: scanRecipe
        case .mergeDrafts: mergeDrafts
        case .revise: revise
        case .milestones: milestones
        case .ringtoneCard: card
        }
    }

    private var settings: some View {
        VStack(spacing: 10) {
            ClipButton(key: "storage.title", icon: "internaldrive", id: "settings.storage") { model.show(.storage) }
            ClipButton(key: "settings.recommend", icon: "square.and.arrow.up", id: "settings.recommend", action: model.recommend)
            ClipButton(key: "settings.rate", icon: "star", id: "settings.rate") { requestReview() }
            ContactSupport()
            ClipButton(key: "privacy.title", icon: "hand.raised", id: "settings.privacy") { model.show(.privacy) }
        }
    }

    private var storage: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(L.t("storage.detail")).font(.footnote).foregroundStyle(.secondary)
            if model.drafts.isEmpty { Text(L.t("storage.empty")).foregroundStyle(.secondary) }
            ForEach(model.state.sources) { source in
                VStack(alignment: .leading, spacing: 9) {
                    Text(source.title).font(.headline)
                    Text(ByteCountFormatter.string(fromByteCount: model.sourceSizes[source.id] ?? source.bytes, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(model.drafts.filter { $0.sourceID == source.id }) { draft in
                        Button(role: .destructive) { toDelete = draft } label: {
                            Label(L.f("storage.deleteDraftAt", draft.updatedAt.formatted(date: .abbreviated, time: .shortened)),
                                  systemImage: "trash")
                        }
                        .accessibilityIdentifier("storage.draft.\(draft.id)")
                        .frame(minHeight: 44)
                    }
                    ForEach(model.state.records.filter { $0.spec.sourceID == source.id && model.availableRecords.contains($0.id) }) { record in
                        Button(role: .destructive) { fileToDelete = record } label: {
                            Text(L.f("storage.deleteFileAt", record.fileName,
                                     ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file)))
                                .multilineTextAlignment(.leading)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("storage.file.\(record.id)")
                    }
                }
                Divider()
            }
        }
        .confirmationDialog(L.t("storage.confirm"), isPresented: Binding(
            get: { toDelete != nil || fileToDelete != nil },
            set: { if !$0 { toDelete = nil; fileToDelete = nil } }
        ), titleVisibility: .visible) {
            Button(L.t("common.delete"), role: .destructive) {
                if let draft = toDelete { model.delete(draft) }
                else if let record = fileToDelete { model.delete(record) }
                toDelete = nil
                fileToDelete = nil
            }.accessibilityIdentifier("storage.confirmDelete")
        }
    }

    private var recording: some View {
        VStack(spacing: 18) {
            Text(ClipClock.display(Int64(audio.elapsed * 1000), rate: 1000))
                .font(.largeTitle.monospacedDigit().weight(.bold))
                .accessibilityIdentifier("record.timer")
            ClipButton(key: "recording.stop", icon: "stop.fill", id: "record.stop", primary: true, action: model.stopRecording)
        }.frame(maxWidth: .infinity)
    }

    private var time: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.t("time.hint")).font(.footnote).foregroundStyle(.secondary)
            Text(L.t("editor.start")).font(.subheadline)
            TextField(L.t("editor.start"), text: $start)
                .textFieldStyle(.roundedBorder).font(.body.monospacedDigit()).accessibilityIdentifier("time.start")
                .onChange(of: start) { _, _ in timeIssue = nil }
            Text(L.t("editor.end")).font(.subheadline)
            TextField(L.t("editor.end"), text: $end)
                .textFieldStyle(.roundedBorder).font(.body.monospacedDigit()).accessibilityIdentifier("time.end")
                .onChange(of: end) { _, _ in timeIssue = nil }
            if let timeIssue {
                Text(L.t(timeIssue.messageKey)).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier(timeIssue.messageKey)
            }
            ClipButton(key: "common.apply", icon: "checkmark", id: "time.apply", primary: true) {
                guard let source = model.source, let draft = model.draft else { return }
                do {
                    let range = try ClipClock.editedRange(start: start, end: end, original: draft.selection,
                                                          total: source.frames, rate: source.rate)
                    if range != draft.selection { model.setRange(range) }
                    model.panel = nil
                } catch {
                    timeIssue = error as? TimeEntryIssue ?? .formatError
                }
            }
        }
    }

    private var formats: some View {
        VStack(alignment: .leading, spacing: 12) {
            ClipButton(key: "export.m4a", icon: "arrow.down.to.line", id: "format.m4a") { model.export(.m4a) }
            ClipButton(key: "export.wav", icon: "arrow.down.to.line", id: "format.wav") { model.export(.wav) }
            ClipButton(key: "export.ringtone", icon: "bell", id: "format.m4r") { model.export(.m4r) }
            HStack {
                ForEach(ExportFormat.allCases.filter { ![.wav, .m4a, .m4r].contains($0) }, id: \.self) { value in
                    Button(value.title) { model.export(value) }
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                        .buttonStyle(.bordered).disabled(!model.availableFormats.contains(value))
                        .accessibilityIdentifier("format." + value.rawValue)
                }
            }
            ClipButton(key: "recipe.delivery", icon: "bookmark", id: "format.recipes") {
                model.browseRecipes(.delivery)
            }
            DeliveryControls(model: model, showSound: true, sourceSeconds: model.mergeDuration)
            Text(L.t("export.ringtoneDetail")).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var split: some View {
        if let draft = model.draft, let source = model.source {
            let active = draft.cuts.filter { $0 > draft.selection.start && $0 < draft.selection.end }
            let segments = draft.selection.segments(cuts: active, total: source.frames, rate: source.rate)
            Text(L.t("split.hint")).font(.footnote).foregroundStyle(.secondary)
            Slider(value: $cut, in: Double(draft.selection.start)...Double(draft.selection.end), step: 1)
                .accessibilityLabel(L.t("split.position"))
                .accessibilityValue(ClipClock.display(Int64(cut), rate: source.rate))
                .accessibilityIdentifier("split.position")
                .onChange(of: cut) { _, _ in cutIssue = nil }
            Text(ClipClock.display(Int64(cut), rate: source.rate)).font(.body.monospacedDigit())
            ClipButton(key: "split.add", icon: "plus", id: "split.add") {
                cutIssue = model.addCut(Int64(cut))
            }
            .disabled(draft.cuts.count >= Draft.cutLimit)
            if draft.cuts.count >= Draft.cutLimit || cutIssue == .limit {
                Text(L.f("split.limit", Draft.cutLimit)).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("split.limit")
            } else if cutIssue == .tooClose {
                Text(L.t("split.invalid")).font(.footnote).foregroundStyle(.red)
            }
            ForEach(draft.cuts, id: \.self) { frame in
                HStack {
                    Text(ClipClock.display(frame, rate: source.rate)).monospacedDigit()
                    Spacer()
                    Button(role: .destructive) { model.removeCut(frame); cutIssue = nil } label: {
                        Image(systemName: "trash").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(L.t("common.delete"))
                    .accessibilityIdentifier("split.remove.\(frame)")
                }
            }
            if let segments {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, range in
                    chapterRow(draft, range: range, index: index)
                }
            }
            formatPicker("split.format")
            ClipButton(key: "recipe.delivery", icon: "bookmark", id: "split.recipes") {
                model.browseRecipes(.delivery, returningTo: .split)
            }
            DisclosureGroup(L.t("delivery.settings")) {
                DeliveryControls(model: model, id: "split.delivery", allowWhole: false,
                                 estimateItems: segments?.map { Double($0.count) / Double(source.rate) })
            }
            Button {
                if let segments { model.export(model.deliveryFormat, segments: segments) }
            } label: {
                Text(L.f("split.export", segments?.count ?? 0)).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(segments == nil)
            .accessibilityIdentifier("split.export")
        }
    }

    private var batches: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(L.t("batch.hint")).font(.footnote).foregroundStyle(.secondary)
            ForEach(model.drafts) { item in
                if let source = model.state.source(for: item) {
                    Button {
                        if !model.batchExportSelection.removeIfPresent(item.id), model.batchExportSelection.count < 10 { model.batchExportSelection.insert(item.id) }
                    } label: {
                        HStack {
                            Image(systemName: model.batchExportSelection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            Text(source.title).foregroundStyle(Color.primary)
                            Spacer()
                            Text(ClipClock.display(item.selection.count, rate: source.rate))
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }.frame(minHeight: 44)
                    }
                    .accessibilityAddTraits(model.batchExportSelection.contains(item.id) ? [.isSelected] : [])
                    .accessibilityIdentifier("batch.draft.\(item.id)")
                    Divider()
                }
            }
            let chosen = model.drafts.filter { model.batchExportSelection.contains($0.id) }
            formatPicker("batch.format")
            Toggle(L.t("delivery.whole"), isOn: $model.delivery.wholeTrack).accessibilityIdentifier("batch.whole")
            ClipButton(key: "recipe.delivery", icon: "bookmark", id: "batch.recipes") {
                model.browseRecipes(.delivery, returningTo: .batch)
            }
            DisclosureGroup(L.t("delivery.settings")) {
                DeliveryControls(model: model, id: "batch.delivery", samples: chosen, allowWhole: false)
            }
            Button {
                model.export(model.deliveryFormat, selected: chosen)
            } label: {
                Text(L.f("batch.export", model.batchExportSelection.count)).frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.batchExportSelection.isEmpty)
            .accessibilityIdentifier("batch.export")
        }
    }

    private func formatPicker(_ id: String) -> some View {
        Picker(L.t("export.format"), selection: $model.deliveryFormat) {
            ForEach(ExportFormat.allCases.filter { model.availableFormats.contains($0) }, id: \.self) { value in
                Text(value.title).tag(value)
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier(id)
    }

    private var jobs: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.state.jobs.isEmpty { Text(L.t("jobs.empty")).foregroundStyle(.secondary) }
            let available = Dictionary(uniqueKeysWithValues: model.state.records
                .filter { model.availableRecords.contains($0.id) }.map { ($0.id, $0) })
            ForEach(model.state.jobs) { job in
                let files = job.items.compactMap { available[$0.id] }
                let accepted = files.filter { $0.deliveryIssue == nil }
                if !files.isEmpty && (job.kind == .split || job.kind == .batch) {
                    ClipStateLabel(title: L.f("status.partial", accepted.count, job.items.count - accepted.count),
                                   icon: "checkmark.circle.badge.questionmark", color: .orange)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("job.count.\(job.id)")
                    ClipButton(key: "results.shareAll", icon: "square.and.arrow.up", id: "job.share.\(job.id)") {
                        model.shareAudio(accepted)
                    }.disabled(accepted.isEmpty)
                }
                if job.kind == .split || job.kind == .batch {
                    let flagged = job.items.filter { entry in
                        available[entry.id]?.deliveryIssue != nil || (available[entry.id] == nil && entry.failure != nil)
                    }
                    if !flagged.isEmpty {
                        ClipButton(key: "delivery.redoFlagged", icon: "arrow.clockwise", id: "job.flagged.\(job.id)") {
                            model.revise(flagged, from: job.id)
                        }
                    }
                }
                ForEach(job.items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        ClipStateLabel(title: item.fileName, icon: available[item.id] == nil ? "exclamationmark.circle" : "waveform",
                                       color: available[item.id] == nil ? .orange : ClipTheme.accent)
                        if let record = available[item.id] {
                            Button { Task { await model.present(record, returningTo: .tasks) } } label: {
                                Text(L.t("result.open")).frame(minHeight: 44).contentShape(Rectangle())
                            }
                                .accessibilityIdentifier("job.open.\(item.id)")
                            deliveryCheck(record, batchID: job.id)
                        } else {
                            if let issue = item.failure { Text(L.t(issue.messageKey)).font(.caption).foregroundStyle(.secondary) }
                            Button { model.retry(job, item: item) } label: {
                                Text(L.t("jobs.retry")).frame(minHeight: 44).contentShape(Rectangle())
                            }
                                .accessibilityIdentifier("job.retry.\(item.id)")
                            ClipButton(key: "delivery.revise", icon: "slider.horizontal.3",
                                       id: "job.revise.\(item.id)") { model.revise(item, from: job.id) }
                        }
                    }
                }
                ClipButton(key: "jobs.retryAll", icon: "arrow.clockwise", id: "job.all.\(job.id)") { model.retry(job) }
                Divider()
            }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.history) { record in
                if record.spec.merge == nil, let source = model.source {
                    Text(L.f("history.range", ClipClock.display(record.spec.selection.start, rate: source.rate),
                             ClipClock.display(record.spec.selection.end, rate: source.rate)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    if model.availableRecords.contains(record.id) { Task { await model.present(record) } }
                    else { model.rebuild(record) }
                } label: {
                    Text(record.fileName).frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityIdentifier("history.file.\(record.id)")
                if !model.availableRecords.contains(record.id) { Text(L.t("history.rebuild")).font(.footnote) }
                Divider()
            }
        }
    }

    @ViewBuilder private var result: some View {
        if let record = model.result {
            exportSummary(record)
            deliveryCheck(record)
            if record.spec.merge == nil, record.spec.delivery != nil || record.spec.sound != nil {
                ClipButton(key: audio.playing == "result.originalAudio" ? "play.pause" : "sound.original",
                           icon: "waveform", id: "result.originalAudio") { model.previewOriginal(record) }
            }
            if record.spec.format == .m4r {
                Label(L.t("ringtone.guide"), systemImage: "bell.badge")
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("result.ringtoneGuide")
                ClipButton(key: "ringtone.card", icon: "rectangle.portrait", id: "result.ringtoneCard", action: model.showRingtoneCard)
            }
            ClipButton(key: "result.share", icon: "square.and.arrow.up", id: "result.share", primary: true) {
                model.shareAudio([record])
            }
            if model.resultBack == .catalog {
                ClipButton(key: "catalog.original", icon: "waveform", id: "result.original") { model.openOriginal(record) }
            }
            if record.spec.merge == nil {
                ClipButton(key: model.milestone == nil ? "card.open" : "card.milestone",
                           icon: "rectangle.portrait", id: "result.card") { model.show(.card) }
            }
            if model.milestone != nil {
                Button { model.hideMilestone() } label: {
                    Text(L.t("result.dismissMilestone")).frame(minHeight: 44).contentShape(Rectangle())
                }
                    .accessibilityIdentifier("result.dismissMilestone")
            }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.f("results.count", model.resultRecords.count)).font(.title2.weight(.bold))
                .accessibilityIdentifier("results.count")
            let accepted = model.resultRecords.filter { $0.deliveryIssue == nil }
            if accepted.count != model.resultRecords.count {
                ClipStateLabel(title: L.f("status.partial", accepted.count, model.resultRecords.count - accepted.count),
                               icon: "exclamationmark.circle", color: .orange)
                ClipButton(key: "delivery.redoFlagged", icon: "arrow.clockwise", id: "results.flagged") {
                    let flagged = model.resultRecords.filter { $0.deliveryIssue != nil }
                    model.revise(flagged.map { ExportItem(id: $0.id, spec: $0.spec, fileName: $0.fileName, replaces: $0.replaces) },
                                 from: flagged.first.flatMap { model.batchID(containing: $0.replaces ?? $0.id) })
                }
            }
            ClipButton(key: "results.shareAll", icon: "square.and.arrow.up", id: "results.shareAll", primary: true) {
                model.shareAudio(accepted)
            }.disabled(accepted.isEmpty)
            ForEach(model.resultRecords) { record in
                Button {
                    let milestone = record.id == model.resultRecords.last?.id ? model.resultListMilestone : nil
                    Task { await model.present(record, milestone: milestone, returningTo: .results) }
                } label: {
                    HStack(spacing: 8) {
                        Text(record.fileName).multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("results.open.\(record.id)")
                deliveryCheck(record, batchID: model.batchID(containing: record.id))
                Divider()
            }
        }
    }

    private func exportSummary(_ record: ExportRecord) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                Text(L.f("result.saved", record.spec.format.title)).accessibilityIdentifier("result.saved")
            }.font(.title2.weight(.bold))
            Text(record.fileName).font(.subheadline).foregroundStyle(.secondary)
            Text(L.f("result.duration", L.number(record.seconds, decimals: 2))).font(.footnote).foregroundStyle(.secondary)
            Text(L.f("delivery.actual", ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file)))
                .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("result.size")
            ClipButton(key: audio.playing == record.id.uuidString ? "play.pause" : "result.preview",
                       icon: audio.playing == record.id.uuidString ? "pause.fill" : "play.fill", id: "result.preview") {
                model.preview(record)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(ClipTheme.outline).allowsHitTesting(false) }
    }

    private var artwork: ShareArtwork? {
        guard model.result != nil || model.milestone != nil else { return nil }
        return ShareArtwork(record: model.result, source: model.resultSource, peaks: model.cardPeaks,
                            milestone: panel == .ringtoneCard ? nil : model.milestone, ringtone: panel == .ringtoneCard)
    }

    @ViewBuilder private var card: some View {
        if let artwork {
            artwork.preview.accessibilityIdentifier("card.preview")
            if panel == .ringtoneCard {
                Text(L.t("ringtone.guide")).font(.subheadline)
            } else {
                Text(artwork.topic).font(.subheadline).foregroundStyle(ClipTheme.accent)
                Text(L.t("card.privacy")).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func cardActions(_ artwork: ShareArtwork) -> some View {
        Group {
            ClipButton(key: "card.share", icon: "square.and.arrow.up", id: "card.share", primary: true) {
                if let data = artwork.png() { model.shareCard(data, topic: artwork.topic) }
                else { model.failure = .export }
            }
            ClipButton(key: "card.copy", icon: "doc.on.doc", id: "card.copy") {
                UIPasteboard.general.string = artwork.topic
                model.notice = L.t("card.copied")
            }
        }
    }

    private var shareSelection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("code.privacy")).font(.subheadline).foregroundStyle(.secondary)
            ClipButton(key: "code.file", icon: "doc", id: "code.shareFile", primary: true, action: model.shareSelection)
            ClipButton(key: "code.copy", icon: "doc.on.doc", id: "code.copy", action: model.copyCode)
        }
    }

    private var importSelection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let code = model.code {
                Text(L.f("history.range", ClipClock.display(code.start, rate: code.timescale),
                         ClipClock.display(code.end, rate: code.timescale)))
                    .font(.body.monospacedDigit())
                    .accessibilityIdentifier("code.range")
                if let source = model.codeSource {
                    Text(source.title).font(.headline)
                    Text(L.t("code.newDraft")).font(.footnote).foregroundStyle(.secondary)
                    ClipButton(key: "common.apply", icon: "checkmark", id: "code.apply", primary: true, action: model.applyCode)
                } else {
                    Text(L.t("code.needSource")).font(.footnote).foregroundStyle(.secondary)
                    ClipButton(key: "code.chooseSource", icon: "doc", id: "code.chooseSource", primary: true) {
                        model.select(.audioOrVideo, codeSource: true)
                    }
                }
            } else {
                Text(L.t("code.pasteHint")).font(.subheadline).foregroundStyle(.secondary)
                TextField(L.t("code.input"), text: $token, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(2...5)
                    .accessibilityIdentifier("code.input")
                PasteButton(payloadType: String.self) { if let value = $0.first { model.importCode(value) } }
                    .accessibilityIdentifier("code.paste")
                ClipButton(key: "code.validate", icon: "checkmark", id: "code.validate", primary: true) {
                    model.importCode(token)
                }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                ClipButton(key: "code.openFile", icon: "doc", id: "code.openFile") { model.select(.selection) }
            }
        }
    }
}

private extension ClipPanel {
    var recipes: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 8) {
                if model.recipeFilter != .delivery {
                    ClipButton(key: "recipe.createTrim", icon: "scissors", id: "recipe.newTrim") { model.show(.makeTrim) }
                }
                if model.recipeFilter != .trim {
                    ClipButton(key: "recipe.createDelivery", icon: "slider.horizontal.3", id: "recipe.newDelivery") {
                        model.show(.makeDelivery)
                    }
                }
            }
            ClipButton(key: "recipe.import", icon: "square.and.arrow.down", id: "recipe.import", action: model.beginRecipeImport)
            if model.savedRecipes.isEmpty {
                ClipStateLabel(title: L.t("recipe.empty"), icon: "bookmark.square",
                               detail: L.t("recipe.emptyDetail"))
            }
            ForEach(model.savedRecipes) { entry in
                recipeRow(entry)
            }
            if let recipeCard {
                let artwork = ShareArtwork(record: nil, source: nil, peaks: [], milestone: nil, recipe: recipeCard)
                artwork.preview.accessibilityIdentifier("recipe.cardPreview")
                ClipButton(key: "card.share", icon: "square.and.arrow.up", id: "recipe.cardShare") {
                    shareRecipeArtwork(artwork)
                }
            }
        }
        .confirmationDialog(L.t("storage.confirm"), isPresented: Binding(
            get: { recipeToDelete != nil }, set: { if !$0 { recipeToDelete = nil } }
        ), titleVisibility: .visible) {
            if let recipeToDelete {
                Button(L.t("common.delete"), role: .destructive) { model.removeRecipe(recipeToDelete) }
            }
        }
    }

    func recipeRow(_ entry: SavedRecipe) -> some View {
        let recipe = entry.recipe
        let canApply = recipe.kind == .trim ? model.source != nil : (model.source != nil || model.mergeClips != nil || model.recipeFilter == .delivery)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button {
                    if canApply { model.applyRecipe(recipe) }
                    else { recipeCard = recipe }
                } label: {
                    ClipStateLabel(title: recipe.name, icon: recipe.kind == .trim ? "scissors" : "shippingbox",
                                   detail: RecipeCaption.summary(recipe))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("recipe.use.\(entry.id)")
                Button { model.shareRecipe(recipe) } label: {
                    Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                }
                .accessibilityLabel(L.t("recipe.share"))
                .accessibilityIdentifier("recipe.share.\(entry.id)")
            }
            HStack(spacing: 4) {
                recipeAction("recipe.shareCode", icon: "text.quote", id: "recipe.code.\(entry.id)") {
                    model.shareRecipe(recipe, codeOnly: true)
                }
                recipeAction("card.share", icon: "photo", id: "recipe.image.\(entry.id)") {
                    shareRecipeArtwork(ShareArtwork(record: nil, source: nil, peaks: [], milestone: nil, recipe: recipe))
                }
                recipeAction("recipe.sample", icon: "waveform", id: "recipe.sample.\(entry.id)") {
                    model.shareRecipeSample(recipe)
                }
                Spacer()
                recipeAction("common.delete", icon: "trash", id: "recipe.delete.\(entry.id)") { recipeToDelete = entry }
            }
        }
        .padding(10).background(ClipTheme.raised, in: RoundedRectangle(cornerRadius: 13))
    }

    func recipeAction(_ key: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 44, height: 44) }
            .accessibilityLabel(L.t(key)).accessibilityIdentifier(id)
    }

    func shareRecipeArtwork(_ artwork: ShareArtwork) {
        if let data = artwork.png() { model.shareCard(data, topic: artwork.topic) }
        else { model.failure = .export }
    }

    var nameField: some View {
        TextField(L.t("recipe.name"), text: $recipeName)
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("recipe.name")
    }

    var makeTrim: some View {
        Group {
            nameField
            Toggle(L.t("recipe.percent"), isOn: $relative.percent).accessibilityIdentifier("recipe.percent")
            TextField(L.t("recipe.head"), value: $relative.head, format: .number)
                .textFieldStyle(.roundedBorder).keyboardType(.decimalPad)
                .accessibilityIdentifier("recipe.head")
            TextField(L.t("recipe.tail"), value: $relative.tail, format: .number)
                .textFieldStyle(.roundedBorder).keyboardType(.decimalPad)
                .accessibilityIdentifier("recipe.tail")
            let recipe = Recipe(name: recipeName, kind: .trim, trim: relative)
            ClipButton(key: "recipe.save", icon: "checkmark", id: "recipe.save", primary: true) { model.createRecipe(recipe) }
                .disabled((try? recipe.checked()) == nil)
        }
    }

    var makeDelivery: some View {
        Group {
            nameField
            DeliveryControls(model: model, id: "recipe.delivery")
            ClipButton(key: "recipe.save", icon: "checkmark", id: "recipe.save", primary: true) {
                var options = model.delivery
                let format = model.deliveryFormat
                if format == .m4r { options.targetSeconds = options.targetSeconds > 0 ? min(30, options.targetSeconds) : 30 }
                if format != .mp3 { options.mode = .cbr }
                model.createRecipe(Recipe(name: recipeName, kind: .delivery, format: format, delivery: options))
            }
            .disabled(recipeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || recipeName.count > 40)
        }
    }

    @ViewBuilder var importRecipe: some View {
        if let recipe = model.pendingRecipe {
            ClipStateLabel(title: recipe.name, icon: recipe.kind == .trim ? "scissors" : "shippingbox",
                           detail: RecipeCaption.summary(recipe))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("recipe.preview")
            ClipButton(key: "recipe.add", icon: "plus", id: "recipe.add", primary: true) { model.createRecipe(recipe, imported: true) }
        } else {
            TextField(L.t("recipe.codeLabel"), text: $token, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...4)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("recipe.input")
            HStack {
                PasteButton(payloadType: String.self) { if let value = $0.first { model.importRecipe(value) } }
                ClipButton(key: "code.validate", icon: "checkmark", id: "recipe.validate") { model.importRecipe(token) }
                    .disabled(token.isEmpty)
            }
            ClipButton(key: "code.openFile", icon: "doc", id: "recipe.openFile") { model.select(.recipe) }
            ClipButton(key: "recipe.scan", icon: "qrcode.viewfinder", id: "recipe.scan") { model.show(.scanRecipe) }
        }
    }

    var scanRecipe: some View {
        Group {
            if canScan {
                RecipeScanner(found: model.importRecipe, failed: { canScan = false })
                    .frame(height: 380).clipShape(RoundedRectangle(cornerRadius: 15))
            } else {
                ClipStateLabel(title: L.t("recipe.scanUnavailable"), icon: "qrcode.viewfinder", color: .orange)
                ClipButton(key: "recipe.import", icon: "doc", id: "recipe.scanFallback", action: model.beginRecipeImport)
            }
        }
        .task {
            guard DataScannerViewController.isSupported else { return }
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            canScan = allowed && DataScannerViewController.isAvailable
        }
    }

    var music: some View {
        LocalMusicPicker(selected: { url, name in
            model.panel = nil
            model.importLocalMusic(url, name: name)
        }, failed: {
            model.panel = nil
            model.failure = $0
        }, close: { model.panel = nil })
        .frame(minHeight: 530)
    }

    var mergeDrafts: some View {
        Group {
            if model.drafts.isEmpty {
                ClipStateLabel(title: L.t("storage.empty"), icon: "waveform")
            }
            ForEach(model.drafts) { item in
                if let source = model.state.source(for: item) {
                    Button {
                        if !batch.insert(item.id).inserted { batch.remove(item.id) }
                    } label: {
                        ClipStateLabel(title: source.title, icon: batch.contains(item.id) ? "checkmark.circle.fill" : "circle",
                                       detail: ClipClock.display(item.selection.count, rate: source.rate))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("merge.draft.\(item.id)")
                }
            }
            ClipButton(key: "merge.add", icon: "plus", id: "merge.addDrafts", primary: true) {
                model.addMergeDrafts(model.drafts.filter { batch.contains($0.id) })
            }.disabled(batch.isEmpty)
        }
    }

    func chapterRow(_ draft: Draft, range: FrameRange, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button { model.preview(range: range) } label: {
                    Label(L.f("split.preview", index + 1), systemImage: "play.fill").frame(minHeight: 44)
                }.accessibilityIdentifier("split.preview.\(index)")
                Spacer()
                Button {
                    chapterName = draft.chapterNames?[range.start] ?? ""
                    selectedChapter = range
                } label: {
                    Label(draft.chapterNames?[range.start] ?? L.t("split.chapterName"), systemImage: "pencil")
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("split.chapter.\(index)")
            }
            if selectedChapter == range {
                HStack {
                    TextField(L.t("split.chapterName"), text: $chapterName).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("split.chapterInput")
                    Button(L.t("recipe.save")) {
                        model.chapter(chapterName, at: range.start)
                        selectedChapter = nil
                    }.frame(minHeight: 44).accessibilityIdentifier("split.chapterSave")
                }
            }
        }
    }

    var catalog: some View {
        let records = model.searchRecords(search)
        let matches = Set(records.map(\.id))
        return VStack(alignment: .leading, spacing: 14) {
            TextField(L.t("catalog.search"), text: $search)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("catalog.search")
            ClipButton(key: "milestone.history", icon: "trophy", id: "catalog.milestones") { model.show(.milestones) }
            ForEach((model.state.batches ?? []).reversed().filter { batch in
                batch.items.contains { matches.contains($0.id) }
            }) { batch in
                let records = model.records(for: batch)
                ClipStateLabel(title: batch.items.first?.spec.chapter ?? batch.items.first?.fileName ?? L.t("results.title"),
                               icon: "square.stack", detail: batch.authorizedAt.formatted(date: .abbreviated, time: .omitted))
                HStack {
                    ClipButton(key: "result.open", icon: "list.bullet", id: "catalog.batch.\(batch.id)") { model.showBatch(batch) }
                    ClipButton(key: "results.shareAll", icon: "square.and.arrow.up", id: "catalog.share.\(batch.id)") {
                        model.shareAudio(records.filter { $0.deliveryIssue == nil })
                    }.disabled(!records.contains { $0.deliveryIssue == nil })
                }
            }
            ForEach(records) { record in
                HStack {
                    Button {
                        if model.availableRecords.contains(record.id) {
                            Task { await model.present(record, returningTo: .catalog) }
                        } else { model.rebuild(record) }
                    } label: {
                        ClipStateLabel(title: record.fileName, icon: "waveform",
                                       detail: record.createdAt.formatted(date: .abbreviated, time: .omitted))
                    }.buttonStyle(.plain).accessibilityIdentifier("catalog.file.\(record.id)")
                    Button { model.openOriginal(record) } label: {
                        Image(systemName: "scissors").frame(width: 44, height: 44)
                    }.accessibilityLabel(L.t("catalog.original")).accessibilityIdentifier("catalog.original.\(record.id)")
                }
            }
            if records.isEmpty { ClipStateLabel(title: L.t("catalog.empty"), icon: "doc.text.magnifyingglass") }
        }
    }

    var milestones: some View {
        Group {
            if model.unlockedMilestones.isEmpty { ClipStateLabel(title: L.t("milestone.empty"), icon: "trophy") }
            ForEach(model.unlockedMilestones, id: \.count) { value in
                Button { model.showMilestone(value) } label: {
                    ClipStateLabel(title: L.f("card.achievement", value.count), icon: "trophy", color: .orange)
                        .padding(10).background(ClipTheme.raised, in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain).accessibilityIdentifier("milestone.open.\(value.count)")
            }
        }
    }

    var revise: some View {
        Group {
            if let item = model.revision {
                ClipStateLabel(title: model.revisions.count == 1 ? item.fileName : L.f("results.count", model.revisions.count),
                               icon: "slider.horizontal.3")
                ClipButton(key: "recipe.delivery", icon: "bookmark", id: "revision.recipes") {
                    model.browseRecipes(.delivery, returningTo: .revise)
                }
                DeliveryControls(model: model, id: "revision", allowWhole: false, sourceSeconds: model.revisionSeconds)
                ClipButton(key: "jobs.retry", icon: "arrow.clockwise", id: "revision.run", primary: true) {
                    model.submitRevision()
                }
            }
        }
    }

    @ViewBuilder func deliveryCheck(_ record: ExportRecord, batchID: UUID? = nil) -> some View {
        if let issue = record.deliveryIssue {
            ClipStateLabel(title: L.t(issue.messageKey), icon: "externaldrive.badge.exclamationmark", color: .red,
                           detail: ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))
            ClipButton(key: "delivery.revise", icon: "slider.horizontal.3", id: "delivery.revise.\(record.id)") {
                model.revise(ExportItem(id: record.id, spec: record.spec, fileName: record.fileName, replaces: record.replaces),
                             from: batchID ?? model.batchID(containing: record.id)
                                ?? record.replaces.flatMap(model.batchID(containing:)))
            }
        }
    }
}

private extension Set {
    mutating func removeIfPresent(_ value: Element) -> Bool { remove(value) != nil }
}
