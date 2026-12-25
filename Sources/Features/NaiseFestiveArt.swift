import SwiftUI

/// Original vector motifs for Malaysian celebrations, drawn on a 24-point grid.
/// Paths are parsed once and reused; nothing here enters the exported video.
struct NaiseFestiveArt: View {
    let name: String

    var body: some View {
        ZStack {
            ForEach(Self.library[name] ?? []) { layer in
                if layer.stroke > 0 {
                    paint(layer.path.stroke(style: StrokeStyle(lineWidth: layer.stroke, lineCap: .round, lineJoin: .round)), layer.color)
                } else {
                    paint(layer.path.fill(), layer.color)
                }
            }
        }
        .frame(width: 24, height: 24)
    }

    /// Layers without their own color take the theme color from the parent.
    @ViewBuilder private func paint<Content: View>(_ content: Content, _ color: Color?) -> some View {
        if let color { content.foregroundStyle(color) } else { content }
    }

    static func contains(_ name: String) -> Bool { library[name] != nil }

    private struct Layer: Identifiable {
        let id: Int
        let path: Path
        let stroke: CGFloat
        let color: Color?
    }

    private static let library: [String: [Layer]] = source.mapValues { items in
        items.enumerated().map { index, item in
            Layer(id: index, path: parse(item.0), stroke: CGFloat(item.1), color: item.2.map(color))
        }
    }

    private static func color(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    /// M x y, L x y, Q controlX controlY x y, E x y width height (ellipse), Z.
    private static func parse(_ text: String) -> Path {
        var path = Path()
        var command: Character = " "
        var digits = ""
        func run() {
            let v = digits.split(separator: " ").compactMap { Double($0) }
            switch command {
            case "M" where v.count == 2: path.move(to: CGPoint(x: v[0], y: v[1]))
            case "L" where v.count == 2: path.addLine(to: CGPoint(x: v[0], y: v[1]))
            case "Q" where v.count == 4: path.addQuadCurve(to: CGPoint(x: v[2], y: v[3]), control: CGPoint(x: v[0], y: v[1]))
            case "E" where v.count == 4: path.addEllipse(in: CGRect(x: v[0], y: v[1], width: v[2], height: v[3]))
            case "Z": path.closeSubpath()
            default: break
            }
        }
        for character in text {
            if character.isLetter {
                run()
                command = character
                digits = ""
            } else {
                digits.append(character)
            }
        }
        run()
        return path
    }

    private typealias Item = (String, Double, UInt32?)

    private static let firecracker: [Item] = [
        ("M12 1 L12 23", 1.0, 0xF2C14E),
        ("M13.2 3 L17.799999999999997 4.8 L16.4 8 L11.799999999999999 6.2 Z", 0.0, 0xC8202F),
        ("M13.2 9 L17.799999999999997 10.8 L16.4 14 L11.799999999999999 12.2 Z", 0.0, 0xC8202F),
        ("M13.2 15 L17.799999999999997 16.8 L16.4 20 L11.799999999999999 18.2 Z", 0.0, 0xC8202F),
        ("M10.8 3 L6.200000000000001 4.8 L7.6000000000000005 8 L12.200000000000001 6.2 Z", 0.0, 0xC8202F),
        ("M10.8 9 L6.200000000000001 10.8 L7.6000000000000005 14 L12.200000000000001 12.2 Z", 0.0, 0xC8202F),
        ("M10.8 15 L6.200000000000001 16.8 L7.6000000000000005 20 L12.200000000000001 18.2 Z", 0.0, 0xC8202F),
    ]
    private static let wau: [Item] = [
        ("M12.00 1.00 Q3.40 8.70 12.00 15.00 Q20.60 8.70 12.00 1.00 Z", 0.0, nil),
        ("M17.12 12.51 L17.81 13.83 L18.16 15.28 L18.15 16.77 L17.79 18.22 L17.09 19.54 L16.10 20.65 L14.87 21.49 L13.48 22.02 L12.00 22.20 L10.52 22.02 L9.13 21.49 L7.90 20.65 L6.91 19.54 L6.21 18.22 L5.85 16.77 L5.84 15.28 L6.19 13.83 L6.88 12.51 L6.88 12.51 L6.80 13.51 L6.92 14.51 L7.23 15.47 L7.72 16.35 L8.36 17.12 L9.15 17.75 L10.04 18.21 L11.00 18.50 L12.00 18.60 L13.00 18.50 L13.96 18.21 L14.85 17.75 L15.64 17.12 L16.28 16.35 L16.77 15.47 L17.08 14.51 L17.20 13.51 L17.12 12.51 Z", 0.0, nil),
        ("M12 1 L12 22", 0.9, 0xF2C14E),
        ("M6 7.4 Q12 11 18 7.4", 0.9, 0xF2C14E),
    ]
    private static let snow: [Item] = [
        ("E7.00 7.00 10.00 10.00", 0.0, nil),
    ]

    private static let source: [String: [Item]] = [
        "naise.firecracker": firecracker,
        "naise.wau": wau,
        "naise.snow": snow
    ]
}
