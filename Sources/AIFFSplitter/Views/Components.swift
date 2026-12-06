// Adapted from LUFSMeter
import SwiftUI
import LoudnessKit

enum TileStatus {
    case neutral, good, warn, bad

    var color: Color {
        switch self {
        case .neutral: return .secondary
        case .good: return .green
        case .warn: return .orange
        case .bad: return .red
        }
    }
}

struct StatTile: View {
    let title: String
    let value: String
    var unit: String = ""
    var status: TileStatus = .neutral
    var subtitle: String? = nil
    var help: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(status == .neutral ? Color.primary : status.color)
                if !unit.isEmpty {
                    Text(unit).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let subtitle {
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(status == .neutral ? Color.secondary.opacity(0.08) : status.color.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(status == .neutral ? Color.clear : status.color.opacity(0.35), lineWidth: 1)
        )
        .help(help)
    }
}

struct RecommendationRow: View {
    let rec: Recommendation

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: Palette.severityIcon(rec.severity))
                .foregroundStyle(Palette.severity(rec.severity))
                .font(.system(size: 15))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text(rec.title).font(.callout.weight(.semibold))
                if !rec.detail.isEmpty {
                    Text(rec.detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let logic = rec.logic {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "slider.horizontal.3").foregroundStyle(.tint).font(.caption)
                        Text(logic).font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.08)))
                }
            }
            .textSelection(.enabled)
        }
        .padding(.vertical, 4)
    }
}

struct SectionHeader: View {
    let title: String
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage).foregroundStyle(.secondary) }
            Text(title).font(.headline)
        }
    }
}

struct LegendSwatch: View {
    let color: Color
    let label: String
    var dashed = false

    var body: some View {
        HStack(spacing: 4) {
            Capsule()
                .fill(color)
                .frame(width: 14, height: dashed ? 2 : 3)
                .opacity(dashed ? 0.8 : 1)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Status helpers shared by tiles and the comparison table.
enum StatusRules {
    static func integrated(_ value: Double?, _ p: TargetProfile) -> TileStatus {
        guard let v = value else { return .neutral }
        let d = v - p.integrated
        if abs(d) <= p.tolerance { return .good }
        if d < 0 {
            switch p.normalization {
            case .downOnly, .deliverySpec: return .bad
            case .upAndDown: return .warn
            case .upToPeakLimit: return .warn
            }
        }
        return p.normalization == .deliverySpec ? .bad : .warn
    }

    static func truePeak(_ value: Double, _ p: TargetProfile) -> TileStatus {
        guard value.isFinite else { return .neutral }
        if value > 0 { return .bad }
        if value > p.maxTruePeak + 0.05 { return .warn }
        return .good
    }

    static func plr(_ value: Double?) -> TileStatus {
        guard let v = value else { return .neutral }
        if v < 7 { return .bad }
        if v < 8 { return .warn }
        return .good
    }

    static func lra(_ value: Double?, _ p: TargetProfile) -> TileStatus {
        guard let v = value else { return .neutral }
        if let m = p.lraMax { return v > m ? .warn : .good }
        return .neutral
    }
}
