import AppKit
import SwiftUI

private let frostBlue = NSColor(srgbRed: 0.83, green: 0.95, blue: 1, alpha: 1)
private let deepBlue = NSColor(srgbRed: 0.12, green: 0.33, blue: 0.46, alpha: 1)

extension Client {
    var ink: NSColor {
        switch self {
        case .codex:
            return NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? frostBlue : deepBlue
            }
        case .claude: return .systemOrange
        case .openCode: return NSColor(srgbRed: 0.44, green: 0.72, blue: 0.35, alpha: 1)
        }
    }
    // Wallpaper and menu bar tint can differ from the panel appearance.
    var menuInk: NSColor { self == .codex ? frostBlue : ink }
    var color: Color { Color(nsColor: ink) }
}

struct Ring: View {
    let clients: [Client]
    let rings: [Client: Limit]
    let selected: Limit?
    let now: Date
    var body: some View {
        ZStack {
            ForEach(Array(clients.enumerated()), id: \.element) { index, client in
                let width: CGFloat = index == 0 ? 4 : 4.5
                ZStack {
                    Circle().stroke(client.color.opacity(0.16), lineWidth: width)
                    if let limit = rings[client], !limit.expired(now), limit.remaining > 0 {
                        Circle().trim(from: 0, to: limit.remaining / 100)
                            .stroke(client.color, style: StrokeStyle(lineWidth: width, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }.padding(CGFloat(index) * 6.5 + 2)
            }
            Text(selected?.countdown(now) ?? "").font(.system(size: 17, weight: .semibold, design: .rounded))
                .foregroundStyle(selected?.client.color ?? .secondary)
        }.frame(width: 78, height: 78)
    }
}

extension Intensity {
    var color: Color {
        switch self {
        case .light: return Color(red: 0.56, green: 0.83, blue: 0.52)
        case .standard: return Color(red: 0.24, green: 0.66, blue: 0.57)
        case .strong: return Color(red: 0.29, green: 0.47, blue: 0.72)
        case .max: return Color(red: 0.45, green: 0.32, blue: 0.66)
        case .unknown: return .gray
        }
    }
}

struct ChatRow: View {
    let session: SessionUsage
    let url: URL?
    let maximum: Int64
    var details: String {
        let usage = session.usage
        return "\(session.client.rawValue) · \(session.name)\nInput: \(usage.input), cache reads: \(usage.cached), output: \(usage.output)"
    }
    var contents: some View {
        HStack(spacing: 8) {
            Text(session.client.badge).font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(session.client.color).frame(width: 22, height: 19)
                .background(session.client.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(session.name).font(.system(size: 12)).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(compactNumber(session.usage.total)).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(.secondary)
                }
                Canvas { context, size in
                    context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.primary.opacity(0.07)))
                    var offset = CGFloat.zero
                    for stripe in session.stripes {
                        let width = size.width * Double(stripe.tokens) / Double(max(1, maximum))
                        context.fill(Path(CGRect(x: offset, y: 0, width: width, height: size.height)), with: .color(stripe.tone.color))
                        offset += width
                    }
                }.frame(height: 4).clipShape(Capsule())
            }
        }
    }
    var body: some View {
        if let url {
            Button {
                NSWorkspace.shared.open(url)
            } label: { contents }.buttonStyle(.plain).help(details + "\nOpen chat in \(session.client.rawValue)")
        } else { contents.help(details) }
    }
}

@MainActor func statusImage(clients: [Client], rings: [Client: Limit], selected: Limit?, now: Date) -> NSImage {
    let image = NSImage(size: NSSize(width: 26, height: 22), flipped: false) { _ in
        let center = NSPoint(x: 13, y: 11)
        let available = clients.enumerated().filter { rings[$0.element].map { !$0.expired(now) } == true }
        let ringSpacing = 2.25
        for (index, client) in available {
            let radius = 10.25 - Double(index) * ringSpacing
            let track = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            client.menuInk.withAlphaComponent(0.26).setStroke()
            track.lineWidth = 1.15; track.stroke()
            guard let limit = rings[client], limit.remaining > 0 else { continue }
            let arc = NSBezierPath()
            arc.lineWidth = index == 0 ? 1.35 : 1.65
            arc.lineCapStyle = .round
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * limit.remaining / 100, clockwise: true)
            client.menuInk.setStroke()
            arc.stroke()
        }
        if available.isEmpty {
            let track = NSBezierPath(ovalIn: NSRect(x: 3, y: 1, width: 20, height: 20))
            NSColor.white.withAlphaComponent(0.65).setStroke()
            track.lineWidth = 1.15
            track.stroke()
        }
        guard let selected else { return true }
        let text = selected.countdown(now)
        let innerRadius = 10.25 - Double(available.last?.offset ?? 0) * ringSpacing
        let maximumWidth = (innerRadius - 1) * 2
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        let measured = text.size(withAttributes: [.font: font]).width
        let pointSize = font.pointSize * min(1, maximumWidth / max(1, measured))
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.65)
        shadow.shadowOffset = .zero
        shadow.shadowBlurRadius = 1
        let attrs: [NSAttributedString.Key: Any] = [.shadow: shadow, .font: NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: .medium),
                                                     .foregroundColor: NSColor.white]
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2), withAttributes: attrs)
        return true
    }
    image.isTemplate = false
    return image
}
