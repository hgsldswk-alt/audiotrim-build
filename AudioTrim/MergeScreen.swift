import SwiftUI

@MainActor
struct MergeScreen: View {
    @ObservedObject var model: ClipController
    @ObservedObject var audio: LocalAudio
    let clips: [ClipController.MergeClip]
    @State private var editing: EditMode = .inactive

    private var total: String {
        let seconds = model.mergeDuration ?? 0
        return ClipClock.display(Int64((seconds * 100).rounded()), rate: 100)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button { model.home() } label: {
                    Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                }
                .accessibilityLabel(L.t("app.name"))
                .accessibilityIdentifier("merge.home")
                Spacer()
                if clips.count > 1 || editing.isEditing {
                    EditButton().frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("merge.reorder")
                }
                Button { model.show(.mergeDrafts) } label: {
                    Image(systemName: "square.stack").frame(width: 44, height: 44)
                }
                .accessibilityLabel(L.t("merge.drafts"))
                .accessibilityIdentifier("merge.fromDrafts")
                Button { model.select(.merge) } label: {
                    Label(L.t("merge.add"), systemImage: "plus")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("merge.add")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)

            Text(L.t("merge.title"))
                .font(.largeTitle.weight(.heavy))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("merge.title")
                .padding(.horizontal, 21)
                .padding(.bottom, 15)

            List {
                ForEach(clips) { clip in
                    row(clip)
                        .listRowBackground(ClipTheme.paper)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { model.removeMergeClip(clip) } label: {
                                Label(L.t("common.delete"), systemImage: "trash")
                            }
                        }
                }
                .onMove(perform: model.moveMergeClips)
                if clips.count > 1 {
                    ForEach(0..<(clips.count - 1), id: \.self) { index in
                        Button { model.previewJoint(index) } label: {
                            Label(L.f("merge.joint", index + 1, index + 2),
                                  systemImage: audio.playing == "joint.\(index)" ? "stop.fill" : "repeat")
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("merge.joint.\(index)")
                        .listRowBackground(ClipTheme.paper)
                    }
                }
                if clips.count < 2 {
                    Text(L.t("merge.minimum"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .listRowBackground(ClipTheme.paper)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text(L.t("merge.interval")).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                Picker(L.t("merge.interval"), selection: Binding(get: { model.mergeGap }, set: {
                    model.transition(gap: $0, fade: 0)
                })) {
                    ForEach(MergeGap.allCases, id: \.self) { gap in
                        Text(L.number(gap.seconds, decimals: gap == .half ? 1 : 0)).tag(gap)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("merge.interval")
                HStack {
                    Picker(L.t("merge.crossfade"), selection: Binding(get: { model.crossfade }, set: {
                        model.transition(gap: $0 > 0 ? .none : model.mergeGap, fade: $0)
                    })) {
                        Text(L.t("export.fadeOff")).tag(0.0)
                        Text("0.25 s").tag(0.25)
                        Text("0.5 s").tag(0.5)
                    }.accessibilityIdentifier("merge.crossfade")
                    Spacer()
                    if model.mergeTransitionChanged {
                        Button(L.t("editor.undo"), action: model.undoTransition)
                            .frame(minHeight: 44).accessibilityIdentifier("merge.undo")
                    }
                }
                HStack {
                    Text(L.t("merge.total")).foregroundStyle(.secondary)
                    Spacer()
                    Text(total).monospacedDigit().accessibilityIdentifier("merge.duration")
                }
                .font(.subheadline.weight(.semibold))
                HStack {
                    Button { model.exportMerge(format: model.deliveryFormat) } label: {
                        Label(L.f("delivery.export", model.deliveryFormat.title), systemImage: "arrow.down.to.line")
                            .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(.white)
                            .background(ClipTheme.accentFill, in: RoundedRectangle(cornerRadius: 13))
                    }.buttonStyle(.plain).disabled(clips.count < 2).accessibilityIdentifier("merge.export")
                    ClipButton(key: "export.format", icon: "slider.horizontal.3", id: "merge.format") { model.show(.format) }
                }
            }
            .padding(.horizontal, 21)
            .padding(.vertical, 12)
            .background(ClipTheme.paper)
        }
        .environment(\.editMode, $editing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("merge-screen")
    }

    private func row(_ clip: ClipController.MergeClip) -> some View {
        let playing = audio.playing == clip.id.uuidString
        return HStack(spacing: 12) {
            Button { model.preview(clip) } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ClipTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(ClipTheme.selected, in: RoundedRectangle(cornerRadius: 11))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L.f(playing ? "merge.pause" : "merge.preview", clip.name))
            .accessibilityIdentifier("merge.preview.\(clip.id)")
            VStack(alignment: .leading, spacing: 3) {
                Text(clip.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(ClipClock.display(model.delivery.wholeTrack ? clip.source.frames : clip.durationFrames, rate: clip.source.rate))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
        }
    }
}
