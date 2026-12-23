import SwiftUI
import DiskPulseCore

enum Appearance: String, CaseIterable {
    case system = "System", light = "Light", dark = "Dark"

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var icon: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }
}

private extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

struct Tahoe {
    let dark: Bool
    init(_ scheme: ColorScheme) { dark = scheme == .dark }

    private func adaptive(_ night: UInt32, _ day: UInt32) -> Color {
        Color(hex: dark ? night : day)
    }

    var base: Color { adaptive(0x15161A, 0xF8F9FB) }
    var chrome: Color { adaptive(0x1B1D22, 0xF1F3F6) }
    var elevated: Color { adaptive(0x30333B, 0xFFFFFF) }
    var ink: Color { adaptive(0xF2F3F6, 0x14171F) }
    var sub: Color { adaptive(0xA3A9B6, 0x5C6370) }
    var muted: Color { adaptive(0x878F9F, 0x6A7384) }
    var accent: Color { adaptive(0x79ACFC, 0x2D6CDF) }
    var growth: Color { adaptive(0xE58E52, 0xC95B1E) }
    var warning: Color { adaptive(0xF2B85B, 0x925708) }
    var good: Color { adaptive(0x4BB58B, 0x1F855C) }
    var line: Color { ink.opacity(0.13) }
    var track: Color { ink.opacity(0.075) }
    var surface: Color { ink.opacity(0.035) }
    var selected: Color { accent.opacity(dark ? 0.14 : 0.09) }

    func delta(_ bytes: Int64) -> Color { bytes > 0 ? growth : bytes < 0 ? good : muted }

    func category(_ purpose: PurposeCategory) -> Color {
        switch purpose {
        case .development: adaptive(0x6B9BE8, 0x3B76D8)
        case .containersAndVMs: adaptive(0x8C7FD6, 0x7163C4)
        case .appsAndSupport: adaptive(0x4AA89A, 0x248F7E)
        case .aiAndModels: adaptive(0xC69A5C, 0xB58038)
        case .personal: adaptive(0xC97A8E, 0xB85D75)
        case .systemAndCaches: adaptive(0x5F8699, 0x467387)
        case .backupsAndSync, .otherData: adaptive(0x535A68, 0x818999)
        case .unattributed: adaptive(0x858B99, 0xA8AFBC)
        }
    }
}

extension EnvironmentValues {
    var tahoe: Tahoe { Tahoe(colorScheme) }
}

extension View {
    func panel(_ fill: Color, border: Color = .clear, radius: CGFloat = 9) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(fill, in: shape).overlay(shape.strokeBorder(border, lineWidth: 0.8))
    }

    func captionStyle(_ color: Color) -> some View {
        font(.system(size: 10.5, weight: .semibold)).tracking(0.6).textCase(.uppercase).foregroundStyle(color)
    }

    func badge(_ color: Color) -> some View {
        font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .panel(color.opacity(0.10), border: color.opacity(0.17), radius: 6)
    }
}

struct GlassButton: ButtonStyle {
    var primary = false
    @Environment(\.tahoe) private var t
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .medium))
            .foregroundStyle(primary ? Color.white : t.ink)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .panel(primary ? Color(hex: 0x336FD3) : t.base, border: primary ? .clear : t.line, radius: 7)
            .contentShape(Rectangle()).opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
    }
}

struct Choices<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    var pills = false
    var dot: Option?
    let label: (Option) -> String
    @Environment(\.tahoe) private var t

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let active = option == selection
                Button {
                    selection = option
                } label: {
                    HStack(spacing: 5) {
                        Text(label(option)).lineLimit(1)
                        if option == dot { Circle().fill(t.growth).frame(width: 6, height: 6) }
                    }
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? (pills ? t.accent : t.ink) : t.sub)
                    .padding(.horizontal, pills ? 8 : 10).frame(height: 25)
                    .panel(active ? (pills ? t.selected : t.elevated) : .clear,
                           border: active && pills ? t.accent.opacity(0.22) : .clear, radius: 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }.padding(2).panel(pills ? .clear : t.track, radius: 8).fixedSize()
    }
}

struct DeltaBadge: View {
    let bytes: Int64
    var windowLabel: String?
    var isEstimated = false
    var isNeutral = false
    @Environment(\.tahoe) private var t

    var body: some View {
        let color = isNeutral ? t.sub : t.delta(bytes)
        let arrow = bytes == 0 ? "" : bytes > 0 ? "▲ " : "▼ "
        let prefix = isEstimated && bytes > 0 ? "≥ " : ""
        let value = prefix + ByteFormatting.signedDeltaString(bytes)
        Text(windowLabel.map { "\(arrow)\(value) in \($0)" } ?? value)
            .font(.system(size: 11.5, weight: .semibold)).monospacedDigit().lineLimit(1)
            .foregroundStyle(color).padding(.horizontal, 8).padding(.vertical, 4)
            .panel(bytes == 0 ? .clear : color.opacity(0.13), radius: windowLabel == nil ? 6 : 12)
    }
}

struct Meter: View {
    let bytes: Int64
    let total: Int64
    let color: Color
    @Environment(\.tahoe) private var t

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(t.track).overlay(alignment: .leading) {
                Capsule().fill(color).frame(width: proxy.size.width * min(1, max(0, Double(bytes) / Double(max(1, total)))))
            }
        }.frame(height: 5)
    }
}

struct MetricCard: View {
    let title: String
    let value: String
    let detail: String
    var color: Color?
    @Environment(\.tahoe) private var t

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).captionStyle(t.muted)
            Text(value).font(.system(size: 17, weight: .semibold)).foregroundStyle(color ?? t.ink)
                .lineLimit(1).minimumScaleFactor(0.8)
            Text(detail).font(.system(size: 11)).foregroundStyle(t.sub).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .monospacedDigit().padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .panel(t.base, border: t.line)
    }
}
