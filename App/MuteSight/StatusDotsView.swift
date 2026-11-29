import MuteSightCore
import MuteSightVision
import SwiftUI

/// The seven colored dots: what MuteSight thinks is happening on the TV.
struct StatusDotsView: View {
    let snapshot: StatusSnapshot?
    @State private var expanded: DotKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(headline).font(.title3.weight(.semibold))
                Spacer()
                if let s = snapshot, let left = s.adSecondsRemaining {
                    Text(String(format: "Ad ends in %d:%02d", left / 60, left % 60))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let s = snapshot, !s.reason.isEmpty {
                Text(s.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            ForEach(DotKind.allCases, id: \.self) { kind in
                DotRow(kind: kind, dot: snapshot?.dot(kind), expanded: expanded == kind)
                    .contentShape(Rectangle())
                    .onTapGesture { expanded = expanded == kind ? nil : kind }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.06)))
    }

    private var headline: String {
        guard let s = snapshot else { return "Waiting for the picture" }
        switch s.phase {
        case .content: return "Show is on"
        case .ad: return "Ad break"
        case .preview: return "Preview or promo"
        case .unsure: return "Not sure yet"
        }
    }
}

struct DotRow: View {
    let kind: DotKind
    let dot: Dot?
    let expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                DotView(color: color, hollow: dot == nil || dot?.level == .unknown)
                Text("\(index). \(kind.title)").font(.body)
                Spacer()
                Text(stateWord).font(.subheadline.weight(.medium)).foregroundStyle(color)
            }
            if kind == .content, let v = dot?.value {
                ProgressView(value: v).tint(color)
            }
            if expanded, let dot {
                Text(dot.detail + String(format: " · confidence %.0f%%", dot.confidence * 100))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var index: Int { (DotKind.allCases.firstIndex(of: kind) ?? 0) + 1 }

    private var stateWord: String {
        guard let dot else { return "–" }
        switch kind {
        case .sound:
            return dot.level == .on ? "On" : dot.level == .off ? "Off" : "Unknown"
        case .content:
            return String(format: "%.0f%%", (dot.value ?? 0) * 100)
        default:
            switch dot.level {
            case .on: return "Yes"
            case .off: return "No"
            case .uncertain: return "Maybe"
            case .unknown: return "Unknown"
            }
        }
    }

    /// Green = good for watching, red = would mute, amber = maybe, blue/purple = informational, gray = off or unknown.
    private var color: Color {
        guard let dot else { return .gray }
        if kind == .content, let v = dot.value {
            return v >= 0.65 ? .green : v <= 0.35 ? .red : .yellow
        }
        switch dot.level {
        case .unknown:
            return .gray
        case .off where kind != .sound:
            return .gray
        case .uncertain:
            return .yellow
        case .off:
            return .red  // sound off
        case .on:
            switch kind {
            case .sound, .network: return .green
            case .ad: return .red
            case .preview: return .purple
            case .breakSoon: return .orange
            case .sports: return .blue
            case .content: return .green
            }
        }
    }
}

struct DotView: View {
    let color: Color
    let hollow: Bool

    var body: some View {
        ZStack {
            if hollow {
                Circle().stroke(color, lineWidth: 2)
            } else {
                Circle().fill(color)
                Circle().fill(color.opacity(0.35)).blur(radius: 6)
            }
        }
        .frame(width: 18, height: 18)
    }
}

/// "TV found / locked": whether the camera has found the TV and locked onto it (the crop stops moving once locked).
struct TVStatusBadge: View {
    let status: ScreenLocator.Status?

    var body: some View {
        let (text, icon, color): (String, String, Color) = {
            switch status {
            case .locked: return ("TV locked", "lock.fill", .green)
            case .found: return ("TV found", "tv", .yellow)
            case .manual: return ("Manual crop", "crop", .blue)
            case .searching, .none: return ("Looking for the TV", "magnifyingglass", .gray)
            }
        }()
        Label(text, systemImage: icon)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.25)))
            .foregroundStyle(color)
    }
}
