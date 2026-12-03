import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
struct ShareArtwork {
    let record: ExportRecord?
    let source: SourceAsset?
    let peaks: [Double]
    let milestone: Milestone?
    var recipe: Recipe? = nil
    var ringtone = false
    static let samplePeaks = (0..<88).map { index in
        0.12 + 0.67 * abs(sin(Double(index) * 0.92) * cos(Double(index) * 0.17))
    }
    private static let context = CIContext()

    static var storeURL: URL? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "APP_STORE_ID") as? String,
              !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return URL(string: "https://apps.apple.com/app/id\(id)")
    }

    var topic: String {
        if recipe != nil { return L.t("recipe.topics") }
        if ringtone { return L.t("ringtone.topics") }
        let seconds = max(1, Int(duration.rounded()))
        if let milestone, milestone.seconds == 0 { return L.f("card.achievement", milestone.count) + "\n" + L.t("card.tags") }
        return milestone.map { L.f("card.milestoneTopic", $0.count, seconds) } ?? L.f("card.topicText", seconds)
    }
    private var duration: Double {
        if let milestone { return milestone.seconds }
        if let record, let source, record.spec.merge == nil, record.spec.format != .m4r { return record.spec.expectedSeconds(rate: source.rate) }
        return record?.seconds ?? 0
    }

    private var tags: String { recipe != nil ? L.t("recipe.topics") : (ringtone ? L.t("ringtone.topics") : L.t("card.tags")) }
    private var wave: [Double] { recipe != nil || milestone != nil || peaks.isEmpty ? Self.samplePeaks : peaks }

    var preview: some View {
        GeometryReader { proxy in
            layout(width: proxy.size.width)
        }
        .aspectRatio(4 / 5.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .accessibilityElement(children: .contain)
    }

    func png() -> Data? {
        let renderer = ImageRenderer(content: layout(width: 360).environment(\.colorScheme, .light))
        renderer.scale = 3
        return renderer.uiImage?.pngData()
    }

    private func layout(width: CGFloat) -> some View {
        let unit = width / 360
        let header = recipe?.name ?? (ringtone ? L.t("ringtone.card") : nil)
            ?? milestone.map { L.f("card.achievement", $0.count) } ?? L.t("card.headline")
        return VStack(alignment: .leading, spacing: 14 * unit) {
            Text(recipe.map { L.t("recipe." + $0.kind.rawValue) } ?? record?.spec.format.codec ?? L.t("card.milestone"))
                .font(.system(size: 13 * unit, weight: .semibold, design: .monospaced))
                .foregroundStyle(ClipTheme.lavender)
            Text(header)
                .font(.system(size: 30 * unit, weight: .bold))
                .lineLimit(2).minimumScaleFactor(0.7)
            if let recipe {
                Text(RecipeCaption.summary(recipe))
                    .font(.system(size: 15 * unit, weight: .semibold)).lineLimit(2).minimumScaleFactor(0.7)
            } else if duration > 0 && !ringtone {
                HStack(alignment: .firstTextBaseline, spacing: 7 * unit) {
                    Text(L.number(duration, decimals: milestone == nil ? 2 : 0))
                        .font(.system(size: 58 * unit, weight: .heavy, design: .monospaced))
                        .lineLimit(1).minimumScaleFactor(0.45)
                    Text(L.t("duration.unit")).font(.system(size: 17 * unit, weight: .medium))
                }
            }
            Rectangle().fill(ClipTheme.lavender.opacity(0.26)).frame(height: unit)
            GeometryReader { proxy in
                if ringtone {
                    Text(L.t("ringtone.guide")).font(.system(size: 16 * unit, weight: .medium))
                        .lineLimit(10).minimumScaleFactor(0.65)
                        .frame(maxHeight: .infinity, alignment: .center)
                } else {
                    WaveBars(values: wave, tint: ClipTheme.lavender)
                        .frame(height: min(96 * unit, proxy.size.height))
                        .frame(maxHeight: .infinity)
                }
            }
            Rectangle().fill(ClipTheme.lavender.opacity(0.26)).frame(height: unit)
            Text(tags)
                .font(.system(size: 14 * unit, weight: .semibold))
                .foregroundStyle(ClipTheme.lavender)
                .lineLimit(2).minimumScaleFactor(0.75)
            HStack(alignment: .bottom, spacing: 10 * unit) {
                Text(L.t("app.name")).font(.system(size: 15 * unit, weight: .bold))
                    .lineLimit(2).minimumScaleFactor(0.7)
                Spacer(minLength: 1)
                if let recipe, let link = try? recipe.link() {
                    qrSide(link, title: "recipe.codeLabel", size: 91 * unit)
                }
                qrSide(Self.storeURL, title: "card.scan", size: 78 * unit)
            }
        }
        .padding(20 * unit)
        .frame(width: width, height: width * 1.25)
        .foregroundStyle(Color.white)
        .background(LinearGradient(colors: [ClipTheme.card, ClipTheme.accentFill], startPoint: .topLeading,
                                   endPoint: .bottomTrailing))
    }

    private func qrSide(_ url: URL?, title: String, size: CGFloat) -> some View {
        VStack(spacing: 3) {
            if let url, let qr = Self.qr(url) {
                Image(decorative: qr, scale: 1, orientation: .up)
                    .interpolation(.none).resizable().scaledToFit().padding(size * 0.1)
                    .frame(width: size, height: size)
                    .background(Color.white)
                    .accessibilityLabel(L.t(title))
            } else {
                Image(systemName: "app.dashed").frame(width: size, height: size)
                    .accessibilityHidden(true)
            }
            Text(L.t(url == nil ? "card.storePending" : title))
                .font(.system(size: size * 0.13)).lineLimit(2).minimumScaleFactor(0.65)
        }
        .frame(width: size)
    }

    private static func qr(_ url: URL) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return context.createCGImage(output, from: output.extent)
    }
}


enum RecipeCaption {
    static func summary(_ recipe: Recipe) -> String {
        if let trim = recipe.trim {
            let head = L.number(trim.head, decimals: 2)
            let tail = L.number(trim.tail, decimals: 2)
            return L.f("recipe.trimSummary", head, tail, trim.percent ? "%" : "s")
        }
        guard let format = recipe.format, let options = recipe.delivery else { return "" }
        var parts = [format.title]
        if options.rate > 0 { parts.append("\(Double(options.rate) / 1000) kHz") }
        if options.channels > 0 { parts.append(L.t(options.channels == 1 ? "delivery.mono" : "delivery.stereo")) }
        if !format.isLossless && options.kilobits > 0 {
            parts.append(format == .mp3 && options.mode == .vbr
                ? "VBR \(min(100, (options.kilobits - 32) * 100 / 288))%" : "\(options.kilobits) kbps")
        }
        if options.targetBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: options.targetBytes, countStyle: .file))
        }
        if options.targetSeconds > 0 { parts.append("\(L.number(options.targetSeconds, decimals: 2)) s") }
        if options.wholeTrack { parts.append(L.t("delivery.whole")) }
        return parts.joined(separator: " ? ")
    }
}
