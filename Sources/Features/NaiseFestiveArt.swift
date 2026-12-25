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

    private static let moonstar: [Item] = [
        ("M15.44 19.17 L13.53 20.28 L11.40 20.89 L9.19 20.96 L7.02 20.49 L5.04 19.51 L3.35 18.07 L2.07 16.26 L1.27 14.20 L1.00 12.00 L1.27 9.80 L2.07 7.74 L3.35 5.93 L5.04 4.49 L7.02 3.51 L9.19 3.04 L11.40 3.11 L13.53 3.72 L15.44 4.83 L15.44 4.83 L13.97 4.61 L12.47 4.69 L11.02 5.06 L9.68 5.72 L8.50 6.64 L7.52 7.78 L6.80 9.08 L6.35 10.51 L6.20 12.00 L6.35 13.49 L6.80 14.92 L7.52 16.22 L8.50 17.36 L9.68 18.28 L11.02 18.94 L12.47 19.31 L13.97 19.39 L15.44 19.17 Z", 0.0, nil),
        ("M17.60 7.80 L18.64 10.57 L21.59 10.70 L19.28 12.55 L20.07 15.40 L17.60 13.76 L15.13 15.40 L15.92 12.55 L13.61 10.70 L16.56 10.57 Z", 0.0, nil),
    ]
    private static let duitraya: [Item] = [
        ("M4.5 2 L19.5 2 L19.5 22 L4.5 22 Z", 0.0, 0x1F8A54),
        ("M4.5 2 L19.5 2 L12 8.5 Z", 0.0, 0x14663D),
        ("M13.63 18.00 L12.72 18.54 L11.70 18.84 L10.64 18.88 L9.60 18.67 L8.64 18.20 L7.83 17.51 L7.22 16.64 L6.83 15.65 L6.70 14.60 L6.83 13.55 L7.22 12.56 L7.83 11.69 L8.64 11.00 L9.60 10.53 L10.64 10.32 L11.70 10.36 L12.72 10.66 L13.63 11.20 L13.63 11.20 L12.94 11.10 L12.24 11.15 L11.56 11.33 L10.93 11.64 L10.37 12.08 L9.92 12.61 L9.58 13.23 L9.37 13.90 L9.30 14.60 L9.37 15.30 L9.58 15.97 L9.92 16.59 L10.37 17.12 L10.93 17.56 L11.56 17.87 L12.24 18.05 L12.94 18.10 L13.63 18.00 Z", 0.0, 0xF2C14E),
        ("M14.80 12.70 L15.27 13.95 L16.61 14.01 L15.56 14.85 L15.92 16.14 L14.80 15.40 L13.68 16.14 L14.04 14.85 L12.99 14.01 L14.33 13.95 Z", 0.0, 0xF2C14E),
    ]
    private static let angpau: [Item] = [
        ("M5 2 L19 2 L19 22 L5 22 Z", 0.0, 0xC8202F),
        ("M5 2 L19 2 Q12 13 5 2 Z", 0.0, 0x98121F),
        ("E9.70 5.70 4.60 4.60", 0.0, 0xF2C14E),
        ("M9 14 L15 14 M12 11.8 L12 19 M9.6 16.5 L14.4 16.5", 1.3, 0xF2C14E),
    ]
    private static let mandarin: [Item] = [
        ("E3.80 6.40 16.40 15.20", 0.0, 0xF08A24),
        ("M12 6.6 L12 4", 1.3, 0x1F8A54),
        ("M12 5.6 Q15 0.8 20 3 Q17 7 12 5.6 Z", 0.0, 0x1F8A54),
    ]
    private static let firecracker: [Item] = [
        ("M12 1 L12 23", 1.0, 0xF2C14E),
        ("M13.2 3 L17.799999999999997 4.8 L16.4 8 L11.799999999999999 6.2 Z", 0.0, 0xC8202F),
        ("M13.2 9 L17.799999999999997 10.8 L16.4 14 L11.799999999999999 12.2 Z", 0.0, 0xC8202F),
        ("M13.2 15 L17.799999999999997 16.8 L16.4 20 L11.799999999999999 18.2 Z", 0.0, 0xC8202F),
        ("M10.8 3 L6.200000000000001 4.8 L7.6000000000000005 8 L12.200000000000001 6.2 Z", 0.0, 0xC8202F),
        ("M10.8 9 L6.200000000000001 10.8 L7.6000000000000005 14 L12.200000000000001 12.2 Z", 0.0, 0xC8202F),
        ("M10.8 15 L6.200000000000001 16.8 L7.6000000000000005 20 L12.200000000000001 18.2 Z", 0.0, 0xC8202F),
    ]
    private static let candle: [Item] = [
        ("M8.6 10.5 L15.4 10.5 L15.4 22 L8.6 22 Z", 0.0, nil),
        ("M12 1.1999999999999993 Q17.21 7.50 12 9.6 Q6.79 7.50 12 1.1999999999999993 Z", 0.0, 0xFFB13B),
        ("M12 4.8 Q14.60 7.95 12 9 Q9.40 7.95 12 4.8 Z", 0.0, 0xFFF0B8),
    ]
    private static let pelita: [Item] = [
        ("M7.5 11 L16.5 11 L18 22 L6 22 Z", 0.0, nil),
        ("M10.6 11 L10.6 8.6 L13.4 8.6 L13.4 11 Z", 0.0, nil),
        ("M12 0.8000000000000007 Q16.71 6.50 12 8.4 Q7.29 6.50 12 0.8000000000000007 Z", 0.0, 0xFFB13B),
    ]
    private static let kolam: [Item] = [
        ("M12.00 12.00 Q17.83 16.40 22.60 12.00 Q17.83 7.60 12.00 12.00 Z M12.00 12.00 Q13.01 19.23 19.50 19.50 Q19.23 13.01 12.00 12.00 Z M12.00 12.00 Q7.60 17.83 12.00 22.60 Q16.40 17.83 12.00 12.00 Z M12.00 12.00 Q4.77 13.01 4.50 19.50 Q10.99 19.23 12.00 12.00 Z M12.00 12.00 Q6.17 7.60 1.40 12.00 Q6.17 16.40 12.00 12.00 Z M12.00 12.00 Q10.99 4.77 4.50 4.50 Q4.77 10.99 12.00 12.00 Z M12.00 12.00 Q16.40 6.17 12.00 1.40 Q7.60 6.17 12.00 12.00 Z M12.00 12.00 Q19.23 10.99 19.50 4.50 Q13.01 4.77 12.00 12.00 Z", 1.1, nil),
        ("M12.00 12.00 Q13.85 15.58 17.17 14.14 Q15.84 10.78 12.00 12.00 Z M12.00 12.00 Q10.78 15.84 14.14 17.17 Q15.58 13.85 12.00 12.00 Z M12.00 12.00 Q8.42 13.85 9.86 17.17 Q13.22 15.84 12.00 12.00 Z M12.00 12.00 Q8.16 10.78 6.83 14.14 Q10.15 15.58 12.00 12.00 Z M12.00 12.00 Q10.15 8.42 6.83 9.86 Q8.16 13.22 12.00 12.00 Z M12.00 12.00 Q13.22 8.16 9.86 6.83 Q8.42 10.15 12.00 12.00 Z M12.00 12.00 Q15.58 10.15 14.14 6.83 Q10.78 8.16 12.00 12.00 Z M12.00 12.00 Q15.84 13.22 17.17 9.86 Q13.85 8.42 12.00 12.00 Z", 0.0, 0xF2C14E),
        ("E10.40 10.40 3.20 3.20", 0.0, nil),
    ]
    private static let masjid: [Item] = [
        ("M5 22 L5 14 Q5 8 12 5 Q19 8 19 14 L19 22 L14.4 22 L14.4 18 Q12 14.4 9.6 18 L9.6 22 Z", 0.0, nil),
        ("M12 5 L12 1.6", 1.1, nil),
        ("M1.8 22 L1.8 9 L3.2 6 L4.2 9 L4.2 22 Z M19.8 22 L19.8 9 L20.8 6 L22.2 9 L22.2 22 Z", 0.0, nil),
    ]
    private static let kudam: [Item] = [
        ("M8.4 7 L15.6 7 L14.6 9.4 Q20.6 12 19 17.4 Q17.6 22 12 22 Q6.4 22 5 17.4 Q3.4 12 9.4 9.4 Z", 0.0, nil),
        ("M7.4 5.4 L16.6 5.4", 1.6, nil),
        ("M5.6 15.4 Q12 18.4 18.4 15.4", 1.1, 0xFFF0B8),
    ]
    private static let feather: [Item] = [
        ("M12 23 Q11 15 12 9", 1.2, nil),
        ("M12 1 Q21 8 12 17 Q3 8 12 1 Z", 0.0, nil),
        ("E8.70 4.20 6.60 7.60", 0.0, 0x2F6FD6),
        ("E10.40 6.90 3.20 3.80", 0.0, 0xF2C14E),
    ]
    private static let bungaraya: [Item] = [
        ("M12.00 12.00 Q19.40 6.17 12.00 1.40 Q4.60 6.17 12.00 12.00 Z M12.00 12.00 Q19.83 17.24 22.08 8.72 Q15.26 3.16 12.00 12.00 Z M12.00 12.00 Q9.44 21.07 18.23 20.58 Q21.41 12.37 12.00 12.00 Z M12.00 12.00 Q2.59 12.37 5.77 20.58 Q14.56 21.07 12.00 12.00 Z M12.00 12.00 Q8.74 3.16 1.92 8.72 Q4.17 17.24 12.00 12.00 Z", 0.0, nil),
        ("M12 12 Q15 9 18.4 6.4", 1.5, 0xF2C14E),
        ("E17.10 4.70 3.00 3.00", 0.0, 0xF2C14E),
    ]
    private static let wau: [Item] = [
        ("M12.00 1.00 Q3.40 8.70 12.00 15.00 Q20.60 8.70 12.00 1.00 Z", 0.0, nil),
        ("M17.12 12.51 L17.81 13.83 L18.16 15.28 L18.15 16.77 L17.79 18.22 L17.09 19.54 L16.10 20.65 L14.87 21.49 L13.48 22.02 L12.00 22.20 L10.52 22.02 L9.13 21.49 L7.90 20.65 L6.91 19.54 L6.21 18.22 L5.85 16.77 L5.84 15.28 L6.19 13.83 L6.88 12.51 L6.88 12.51 L6.80 13.51 L6.92 14.51 L7.23 15.47 L7.72 16.35 L8.36 17.12 L9.15 17.75 L10.04 18.21 L11.00 18.50 L12.00 18.60 L13.00 18.50 L13.96 18.21 L14.85 17.75 L15.64 17.12 L16.28 16.35 L16.77 15.47 L17.08 14.51 L17.20 13.51 L17.12 12.51 Z", 0.0, nil),
        ("M12 1 L12 22", 0.9, 0xF2C14E),
        ("M6 7.4 Q12 11 18 7.4", 0.9, 0xF2C14E),
    ]
    private static let padi: [Item] = [
        ("M7 23 Q8 11 17 4", 1.2, nil),
        ("M16.60 4.40 Q20.09 3.38 19.96 0.17 Q16.80 0.77 16.60 4.40 Z", 0.0, nil),
        ("M14.40 6.20 Q16.76 8.97 19.63 7.54 Q17.80 4.90 14.40 6.20 Z", 0.0, nil),
        ("M14.40 6.20 Q15.94 2.90 13.44 0.89 Q11.80 3.65 14.40 6.20 Z", 0.0, nil),
        ("M11.90 9.00 Q13.97 11.99 16.97 10.85 Q15.41 8.05 11.90 9.00 Z", 0.0, nil),
        ("M11.90 9.00 Q13.44 5.70 10.94 3.69 Q9.30 6.45 11.90 9.00 Z", 0.0, nil),
        ("M9.90 12.20 Q11.66 15.38 14.76 14.55 Q13.49 11.60 9.90 12.20 Z", 0.0, nil),
        ("M9.90 12.20 Q11.27 8.83 8.67 6.94 Q7.18 9.78 9.90 12.20 Z", 0.0, nil),
    ]
    private static let mooncake: [Item] = [
        ("M19.40 12.00 Q21.16 14.60 22.60 12.00 Q21.16 9.40 19.40 12.00 Z M18.41 15.70 Q18.63 18.83 21.18 17.30 Q21.23 14.33 18.41 15.70 Z M15.70 18.41 Q14.33 21.23 17.30 21.18 Q18.83 18.63 15.70 18.41 Z M12.00 19.40 Q9.40 21.16 12.00 22.60 Q14.60 21.16 12.00 19.40 Z M8.30 18.41 Q5.17 18.63 6.70 21.18 Q9.67 21.23 8.30 18.41 Z M5.59 15.70 Q2.77 14.33 2.82 17.30 Q5.37 18.83 5.59 15.70 Z M4.60 12.00 Q2.84 9.40 1.40 12.00 Q2.84 14.60 4.60 12.00 Z M5.59 8.30 Q5.37 5.17 2.82 6.70 Q2.77 9.67 5.59 8.30 Z M8.30 5.59 Q9.67 2.77 6.70 2.82 Q5.17 5.37 8.30 5.59 Z M12.00 4.60 Q14.60 2.84 12.00 1.40 Q9.40 2.84 12.00 4.60 Z M15.70 5.59 Q18.83 5.37 17.30 2.82 Q14.33 2.77 15.70 5.59 Z M18.41 8.30 Q21.23 9.67 21.18 6.70 Q18.63 5.17 18.41 8.30 Z", 0.0, nil),
        ("E3.60 3.60 16.80 16.80", 0.0, nil),
        ("E6.00 6.00 12.00 12.00", 1.0, 0x7A4212),
        ("M12.00 12.00 Q14.42 14.00 16.40 12.00 Q14.42 10.00 12.00 12.00 Z M12.00 12.00 Q11.48 15.10 14.20 15.81 Q14.94 13.10 12.00 12.00 Z M12.00 12.00 Q9.06 13.10 9.80 15.81 Q12.52 15.10 12.00 12.00 Z M12.00 12.00 Q9.58 10.00 7.60 12.00 Q9.58 14.00 12.00 12.00 Z M12.00 12.00 Q12.52 8.90 9.80 8.19 Q9.06 10.90 12.00 12.00 Z M12.00 12.00 Q14.94 10.90 14.20 8.19 Q11.48 8.90 12.00 12.00 Z", 0.0, 0x7A4212),
    ]
    private static let snow: [Item] = [
        ("E7.00 7.00 10.00 10.00", 0.0, nil),
    ]
    private static let treesnow: [Item] = [
        ("M10.7 19 L13.3 19 L13.3 23 L10.7 23 Z", 0.0, 0x7A4A2A),
        ("M12 11 L21.6 19.4 Q12 21.0 2.4000000000000004 19.4 Z", 0.0, 0x1F7A4D),
        ("M12 6.6 L19.6 13.6 Q12 15.2 4.4 13.6 Z", 0.0, 0x24905B),
        ("M12 2.4 L17.4 8.4 Q12 10.0 6.6 8.4 Z", 0.0, 0x2BA468),
        ("M12 11.3 L17.95 16.81 Q16.03 18.32 14.50 16.30 Q12 18.82 9.70 16.14 Q7.97 18.49 6.05 16.81 Z", 0.0, 0xDCE8F5),
        ("M12 6.5 L16.71 11.14 Q15.19 12.40 13.98 10.72 Q12 12.82 10.18 10.58 Q8.81 12.54 7.29 11.14 Z", 0.0, 0xEDF4FC),
        ("M12 2.1 L15.35 6.12 Q14.27 7.20 13.40 5.76 Q12 7.56 10.70 5.64 Q9.73 7.32 8.65 6.12 Z", 0.0, 0xFFFFFF),
        ("E7.25 16.45 1.90 1.90", 0.0, 0xE0394A),
        ("E14.45 16.85 1.90 1.90", 0.0, 0xF2C14E),
        ("E11.75 12.05 1.70 1.70", 0.0, 0xE0394A),
        ("M12.00 -0.10 L12.57 1.42 L14.19 1.49 L12.92 2.50 L13.35 4.06 L12.00 3.17 L10.65 4.06 L11.08 2.50 L9.81 1.49 L11.43 1.42 Z", 0.0, 0xF2C14E),
    ]
    private static let giftred: [Item] = [
        ("M4 11 L20 11 L20 22 L4 22 Z", 0.0, 0xC8202F),
        ("M2.8 7.4 L21.2 7.4 L21.2 11.4 L2.8 11.4 Z", 0.0, 0xDB3646),
        ("M10.6 7.4 L13.4 7.4 L13.4 22 L10.6 22 Z", 0.0, 0xF2C14E),
        ("M12 7.2 Q5 6.6 6.4 3 Q9.4 1.4 12 7.2 Q14.6 1.4 17.6 3 Q19 6.6 12 7.2 Z", 1.5, 0xF2C14E),
        ("M2.6 7.8 Q3 5.6 5.6 6.2 Q7.4 5 9 6.6 Q10.4 7.8 8 8 Z", 0.0, 0xF7FAFF),
    ]
    private static let giftgreen: [Item] = [
        ("M4 11 L20 11 L20 22 L4 22 Z", 0.0, 0x1F8A54),
        ("M2.8 7.4 L21.2 7.4 L21.2 11.4 L2.8 11.4 Z", 0.0, 0x27A064),
        ("M10.6 7.4 L13.4 7.4 L13.4 22 L10.6 22 Z", 0.0, 0xF7E3A8),
        ("M12 7.2 Q5 6.6 6.4 3 Q9.4 1.4 12 7.2 Q14.6 1.4 17.6 3 Q19 6.6 12 7.2 Z", 1.5, 0xF7E3A8),
        ("M2.6 7.8 Q3 5.6 5.6 6.2 Q7.4 5 9 6.6 Q10.4 7.8 8 8 Z", 0.0, 0xF7FAFF),
    ]

    private static let source: [String: [Item]] = [
        "naise.treesnow": treesnow,
        "naise.giftred": giftred,
        "naise.giftgreen": giftgreen,
        "naise.moonstar": moonstar,
        "naise.duitraya": duitraya,
        "naise.angpau": angpau,
        "naise.mandarin": mandarin,
        "naise.firecracker": firecracker,
        "naise.candle": candle,
        "naise.pelita": pelita,
        "naise.kolam": kolam,
        "naise.masjid": masjid,
        "naise.kudam": kudam,
        "naise.feather": feather,
        "naise.bungaraya": bungaraya,
        "naise.wau": wau,
        "naise.padi": padi,
        "naise.mooncake": mooncake,
        "naise.snow": snow
    ]
}
