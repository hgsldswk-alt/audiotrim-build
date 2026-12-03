import MediaPlayer
import SwiftUI
import UIKit
import Vision
import VisionKit

struct ClipStateLabel: View {
    let title: String
    let icon: String
    var color = ClipTheme.accent
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 39, height: 39)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
    }
}

struct ContactSupport: View {
    static let address = "2522855586@qq.com"
    @Environment(\.openURL) private var openURL
    @State private var showCopy = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                var url = URLComponents()
                url.scheme = "mailto"
                url.path = Self.address
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                url.queryItems = [.init(name: "subject", value: "Quick Audio Trim: WAV Cutter \(version) Feedback")]
                guard let address = url.url else { showCopy = true; return }
                openURL(address) { accepted in if !accepted { showCopy = true } }
            } label: {
                ClipStateLabel(title: L.t("support.contact"), icon: "envelope", detail: Self.address)
                    .padding(10).background(ClipTheme.raised, in: RoundedRectangle(cornerRadius: 13))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("settings.contact")
            if showCopy {
                Button(L.t(copied ? "support.copied" : "support.copy")) {
                    UIPasteboard.general.string = Self.address
                    copied = true
                }.frame(minHeight: 44).accessibilityIdentifier("settings.copyEmail")
            }
        }
    }
}

@MainActor
struct DeliveryControls: View {
    @ObservedObject var model: ClipController
    var id = "delivery"
    var samples: [Draft] = []
    var allowWhole = true
    var showSound = false
    var sourceSeconds: Double? = nil
    var estimateItems: [Double]? = nil

    private var size: Binding<Double> {
        Binding(get: { Double(model.delivery.targetBytes) / 1_000_000 }, set: {
            if $0.isFinite { model.delivery.targetBytes = Int64((max(0, min(10_000, $0)) * 1_000_000).rounded()) }
        })
    }

    private var duration: Binding<Double> {
        Binding(get: { model.delivery.targetSeconds }, set: {
            if $0.isFinite { model.delivery.targetSeconds = max(0, min(86_400, $0)) }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Picker(L.t("export.format"), selection: Binding(get: { model.deliveryFormat }, set: { value in
                model.deliveryFormat = value
                if value != .mp3 { model.delivery.mode = .cbr }
            })) {
                ForEach(ExportFormat.allCases, id: \.self) { value in
                    if model.availableFormats.contains(value) || value == model.deliveryFormat { Text(value.title).tag(value) }
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier(id + ".format")
            let unavailable = ExportFormat.allCases.filter { !model.availableFormats.contains($0) }
            if !unavailable.isEmpty {
                Label(L.f("delivery.unavailable", unavailable.map(\.title).joined(separator: ", ")),
                      systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if allowWhole { Toggle(L.t("delivery.whole"), isOn: $model.delivery.wholeTrack).accessibilityIdentifier(id + ".whole") }
            HStack {
                Picker(L.t("delivery.channels"), selection: $model.delivery.channels) {
                    Text(L.t("delivery.source")).tag(0)
                    Text(L.t("delivery.mono")).tag(1)
                    Text(L.t("delivery.stereo")).tag(2)
                }.accessibilityIdentifier(id + ".channels")
                Spacer()
                if model.deliveryFormat == .ac3 {
                    Text("48 kHz").font(.subheadline)
                } else {
                    Picker(L.t("delivery.rate"), selection: $model.delivery.rate) {
                        Text(L.t("delivery.source")).tag(0)
                        Text("44.1 kHz").tag(44100)
                        Text("48 kHz").tag(48000)
                    }.accessibilityIdentifier(id + ".rate")
                }
            }
            if !model.deliveryFormat.isLossless {
                Picker(L.t(model.deliveryFormat == .mp3 && model.delivery.mode == .vbr ? "delivery.quality" : "delivery.bitrate"),
                       selection: $model.delivery.kilobits) {
                    ForEach(DeliveryOptions.bitRates, id: \.self) { rate in
                        Text(rate == 0 ? L.t("delivery.auto") : bitrateLabel(rate)).tag(rate)
                    }
                }.accessibilityIdentifier(id + ".bitrate")
            }
            if model.deliveryFormat == .mp3 {
                Picker(L.t("delivery.mode"), selection: $model.delivery.mode) {
                    Text("CBR").tag(BitRateMode.cbr)
                    Text("VBR").tag(BitRateMode.vbr)
                }.pickerStyle(.segmented).accessibilityIdentifier(id + ".mode")
            }
            numberField("delivery.targetMB", value: size, suffix: "MB", name: "size")
            numberField("delivery.targetSeconds", value: duration, suffix: "s", name: "duration")
            if let bytes = estimate {
                Label(L.f("delivery.estimate", ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)),
                      systemImage: "internaldrive")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier(id + ".estimate")
            }
            if showSound {
                Divider()
                soundControls
            }
        }
        .padding(12)
        .background(ClipTheme.raised.opacity(0.53), in: RoundedRectangle(cornerRadius: 13))
    }

    private func bitrateLabel(_ rate: Int) -> String {
        if model.deliveryFormat == .mp3 && model.delivery.mode == .vbr { return "\(min(100, (rate - 32) * 100 / 288))%" }
        return "\(rate) kbps"
    }

    private func numberField(_ key: String, value: Binding<Double>, suffix: String, name: String) -> some View {
        HStack {
            Text(L.t(key)).font(.subheadline)
            Spacer()
            TextField("0", value: value, format: .number.grouping(.never))
                .accessibilityLabel(L.t(key)).keyboardType(.decimalPad)
                .textFieldStyle(.roundedBorder).frame(width: 76)
                .accessibilityIdentifier(id + "." + name)
            Text(suffix).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var estimate: Int64? {
        let format = model.deliveryFormat
        let options = model.delivery
        if let seconds = estimateItems ?? sourceSeconds.map({ [$0] }) {
            let source = model.source
            let sourceRate = source?.rate ?? 48000
            let channels = source?.channels ?? 2
            return seconds.reduce(0) {
                $0 + options.estimatedBytes(format: format, rate: options.rate(for: sourceRate, format: format),
                                           channels: options.channelCount(channels), seconds: $1)
            }
        }
        let items = samples.isEmpty ? (model.draft.map { [$0] } ?? []) : samples
        guard !items.isEmpty else { return nil }
        return items.reduce(0) { subtotal, item in
            guard let source = model.state.source(for: item) else { return subtotal }
            let frames = options.wholeTrack ? source.frames : item.removesMiddle == true
                ? source.frames - item.selection.count : item.selection.count
            return subtotal + options.estimatedBytes(format: format, rate: options.rate(for: source.rate, format: format),
                channels: options.channelCount(source.channels), seconds: Double(frames) / Double(source.rate))
        }
    }

    private var soundControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L.t("sound.title")).font(.headline)
            HStack {
                Text(L.t("sound.volume")).font(.subheadline)
                Slider(value: $model.sound.volume, in: 0...2, step: 0.05)
                    .accessibilityLabel(L.t("sound.volume")).accessibilityIdentifier("sound.volume")
                Text(model.sound.volume, format: .percent).monospacedDigit().font(.caption)
            }
            fadePicker("sound.in", seconds: $model.sound.fadeIn)
            fadePicker("sound.out", seconds: $model.sound.fadeOut)
            if model.draft != nil {
                HStack {
                    ClipButton(key: model.audio.playing == "selection.original" ? "play.pause" : "sound.original",
                               icon: "play", id: "sound.original", action: model.previewOriginal)
                    ClipButton(key: model.audio.playing == "selection.processed" ? "play.pause" : "sound.processed",
                               icon: "waveform", id: "sound.processed", action: model.previewProcessed)
                }
            }
        }
    }

    private func fadePicker(_ key: String, seconds: Binding<Double>) -> some View {
        Picker(L.t(key), selection: seconds) {
            ForEach(ExportFade.choices, id: \.self) {
                Text($0 == 0 ? L.t("export.fadeOff") : "\(Int($0)) s").tag($0)
            }
        }.accessibilityIdentifier(key)
    }
}

@MainActor
struct LocalMusicPicker: UIViewControllerRepresentable {
    let selected: (URL, String) -> Void
    let failed: (ClipFailure) -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> MPMediaPickerController {
        let controller = MPMediaPickerController(mediaTypes: .music)
        controller.showsCloudItems = false
        controller.showsItemsWithProtectedAssets = false
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: MPMediaPickerController, context: Context) {}

    final class Coordinator: NSObject, MPMediaPickerControllerDelegate {
        let parent: LocalMusicPicker
        init(parent: LocalMusicPicker) { self.parent = parent }

        func mediaPicker(_ mediaPicker: MPMediaPickerController, didPickMediaItems collection: MPMediaItemCollection) {
            guard let item = collection.items.first else { parent.close(); return }
            guard !item.hasProtectedAsset else { parent.failed(.protected); return }
            guard let url = item.assetURL else { parent.failed(item.isCloudItem ? .cloud : .decoder); return }
            parent.selected(url, (item.title ?? L.t("home.music")) + "." + (url.isFileURL ? url.pathExtension : "m4a"))
        }

        func mediaPickerDidCancel(_ mediaPicker: MPMediaPickerController) { parent.close() }
    }
}

@MainActor
struct RecipeScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    let failed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                recognizesMultipleItems: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        DispatchQueue.main.async {
            do { try scanner.startScanning() }
            catch { failed() }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) { scanner.stopScanning() }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let parent: RecipeScanner
        init(parent: RecipeScanner) { self.parent = parent }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for item in addedItems {
                guard case let .barcode(barcode) = item, let payload = barcode.payloadStringValue,
                      payload.hasPrefix(Recipe.linkPrefix) || payload.hasPrefix("AT1:") else { continue }
                scanner.stopScanning()
                parent.found(payload)
                return
            }
        }
    }
}
