import AVFoundation
import StoreKit
import SwiftUI
import UIKit

@main
struct AudioTrimApp: App {
    var body: some Scene {
        WindowGroup { ClipRoot() }
    }
}

@MainActor
struct ClipRoot: View {
    @StateObject private var model = ClipController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ClipWorkspace(model: model, audio: model.audio)
            .tint(ClipTheme.accent)
            .task { await model.boot() }
            .onOpenURL { model.receive($0) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.foreground() }
                if phase == .background {
                    model.flushDraft()
                    model.audio.pausePlayback()
                    if model.audio.recording { model.stopRecording() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let status = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if status == .began { model.stopForInterruption() }
                else { model.audio.sessionInterrupted(false) }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
                guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
                if model.audio.recording { model.stopRecording() }
                else { model.audio.pausePlayback() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                model.foreground()
            }
    }
}

@MainActor
struct ClipWorkspace: View {
    @ObservedObject var model: ClipController
    @ObservedObject var audio: LocalAudio
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview

    var body: some View {
        ZStack {
            if let clips = model.mergeClips {
                MergeScreen(model: model, audio: audio, clips: clips)
            } else if let draft = model.draft, let source = model.source {
                EditorScreen(model: model, audio: audio, draft: draft, source: source)
            } else {
                HomeScreen(model: model)
            }
        }
        .background(ClipTheme.paper.ignoresSafeArea())
        #if DEBUG
        .overlay(alignment: .top) {
            if model.debugReviewCount > 0 {
                Text(String(model.debugReviewCount)).accessibilityIdentifier("debug.reviewAttempt").allowsHitTesting(false)
            }
        }
        #endif
        .disabled(!model.ready || model.unavailable || model.working)
        .overlay {
            if model.panel == nil && (!model.ready || model.working || model.preparingRecording) {
                OperationStatus(model: model)
                    .padding(18)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
            }
        }
        .overlay {
            if model.unavailable {
                ContentUnavailableView(L.t("error.data"), systemImage: "externaldrive.badge.exclamationmark")
                    .background(ClipTheme.paper.ignoresSafeArea())
            }
        }
        .overlay(alignment: .bottom) {
            if model.panel == nil, let notice = model.notice {
                noticeBar(notice)
            }
        }
        .fileImporter(isPresented: Binding(get: { model.panel == nil && model.pickerShown },
                                           set: { if model.panel == nil { model.pickerShown = $0 } }),
                      allowedContentTypes: model.selectedTypes,
                      allowsMultipleSelection: model.pickerAllowsMultiple, onCompletion: model.picked)
        .sheet(item: $model.panel, onDismiss: model.dismissed) { panel in
            ClipPanel(panel: panel, model: model, audio: audio)
                .environmentObject(model)
        }
        .modifier(FailureAlert(model: model, presented: model.panel == nil))
        .background(ActivityPresenter(activity: model.activity, completion: model.activityEnded))
        .task(id: scenePhase == .active && model.canConsiderReview) {
            guard scenePhase == .active, model.canConsiderReview else { return }
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard !Task.isCancelled else { return }
            await model.considerReview { requestReview() }
        }
    }

    private func noticeBar(_ message: String) -> some View {
        Text(message)
            .font(.footnote.weight(.medium))
            .padding(12)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 75)
            .allowsHitTesting(false)
            .task(id: message) {
                do { try await Task.sleep(nanoseconds: 2_200_000_000) } catch { return }
                if model.notice == message { model.notice = nil }
            }
    }
}

@MainActor
struct OperationStatus: View {
    @ObservedObject var model: ClipController

    var body: some View {
        VStack(spacing: 10) {
            if let progress = model.progress {
                let title = L.t(model.cancelling ? "operation.cancelling" : "operation." + progress.stage.rawValue)
                if let item = progress.item, let total = progress.total, !model.cancelling {
                    Label(L.f("status.exportItems", item, total), systemImage: "doc.badge.arrow.up")
                        .font(.subheadline.weight(.semibold))
                } else if !model.cancelling {
                    Image(systemName: progress.stage == .copy ? "doc.badge.arrow.up" : "waveform")
                        .foregroundStyle(ClipTheme.accent)
                }
                if let fraction = progress.fraction, !model.cancelling {
                    ProgressView(value: fraction, total: 1) {
                        Text(title)
                    } currentValueLabel: {
                        Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    }
                    .frame(maxWidth: 240)
                } else {
                    ProgressView(title)
                }
                if !model.cancelling {
                    Button(L.t("common.cancel"), role: .cancel, action: model.cancelOperation)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("operation.cancel")
                }
            } else {
                ProgressView()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("operation.progress")
    }
}

@MainActor
struct FailureAlert: ViewModifier {
    @ObservedObject var model: ClipController
    let presented: Bool
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if presented, let issue = model.failure {
                let state = issueStyle(issue)
                ClipStateLabel(title: L.t(issue.messageKey), icon: state.symbol, color: state.color)
                    .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
                    .padding(16).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.alert(L.t("common.notice"), isPresented: Binding(
            get: { presented && model.failure != nil },
            set: { _ in }
        ), presenting: model.failure) { issue in
            if issue == .microphone {
                Button(L.t("mic.settings")) {
                    model.failureDismissed()
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }.accessibilityIdentifier("record.settings")
            }
            if (issue == .storage || issue == .cloud) && model.canRetryImport {
                Button(L.t("jobs.retry")) { model.retryImport() }.accessibilityIdentifier("import.retry")
            }
            if presented && model.panel == nil && [.unsupported, .noAudio, .decoder, .protected].contains(issue) {
                Button(L.t("status.chooseFile")) {
                    model.failureDismissed()
                    model.select(.audioOrVideo)
                }
                    .accessibilityIdentifier("import.chooseAnother")
            }
            Button(L.t("common.ok"), role: .cancel, action: model.failureDismissed)
                .accessibilityIdentifier("notice.ok")
        } message: { issue in
            Text(L.t(issue.messageKey))
        }
    }

    private func issueStyle(_ issue: ClipFailure) -> (symbol: String, color: Color) {
        switch issue {
        case .cloud: return ("icloud.and.arrow.down", .orange)
        case .storage, .targetSize, .targetDuration: return ("externaldrive.badge.exclamationmark", .red)
        case .microphone: return ("mic.slash", .orange)
        case .badCode, .differentSource, .presetVersion: return ("doc.on.doc", .red)
        case .noAudio, .unsupported, .decoder: return ("doc.badge.questionmark", .orange)
        case .protected: return ("lock.doc", .orange)
        default: return ("exclamationmark.circle", .orange)
        }
    }
}

@MainActor
private struct ActivityPresenter: UIViewControllerRepresentable {
    let activity: ClipController.Activity?
    let completion: () -> Void

    final class Coordinator {
        var presented: UUID?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        guard let activity, context.coordinator.presented != activity.id else { return }
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            guard coordinator.presented != activity.id else { return }
            guard var presenter = controller.view.window?.rootViewController else { completion(); return }
            while let next = presenter.presentedViewController { presenter = next }
            let share = UIActivityViewController(activityItems: activity.items, applicationActivities: nil)
            share.popoverPresentationController?.sourceView = presenter.view
            share.popoverPresentationController?.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                                                       y: presenter.view.bounds.midY, width: 1, height: 1)
            share.completionWithItemsHandler = { _, _, _, _ in
                DispatchQueue.main.async { completion() }
            }
            coordinator.presented = activity.id
            presenter.present(share, animated: true)
        }
    }
}
