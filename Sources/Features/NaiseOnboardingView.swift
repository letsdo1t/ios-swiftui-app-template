import SwiftUI
import UIKit

/// One-time onboarding. Entirely local: no account, network request,
/// Photos access, or payment is required to finish it.
struct NaiseOnboardingView: View {
    let onFinish: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    @State private var introStarted = false

    private var theme: NaiseTheme { NaiseTheme(isDark: scheme == .dark) }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 18) {
                    topBar
                    Spacer(minLength: 0)
                    illustration(height: min(320, max(235, geo.size.height * 0.42)))
                    pageCopy
                    Spacer(minLength: 16)
                    footer
                }
                .padding(.horizontal, 26)
                .padding(.top, 10)
                .padding(.bottom, 20)
                .frame(minHeight: geo.size.height, alignment: .center)
                .frame(maxWidth: 500)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
        .foregroundStyle(theme.ink)
        .task {
            if reduceMotion { introStarted = true; return }
            do {
                try await Task.sleep(nanoseconds: 70_000_000)
                try Task.checkCancellation()
                introStarted = true
            } catch { }
        }
        .background {
            ZStack {
                LinearGradient(colors: [theme.backgroundTop, theme.backgroundBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [theme.backgroundSheen, .clear], center: UnitPoint(x: 0.5, y: 0.35), startRadius: 0, endRadius: 280)
            }
            .ignoresSafeArea()
        }
    }

    private var topBar: some View {
        HStack {
            if page > 0 {
                Button {
                    go(to: page - 1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background { naiseRoundFill(theme) }
                }
                .buttonStyle(NaisePressStyle())
                .accessibilityLabel("Previous introduction")
            }
            Spacer()
            Button("Skip", action: onFinish)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .buttonStyle(.plain)
        }
        .frame(height: 44)
    }

    private func illustration(height: CGFloat) -> some View {
        Group {
            switch page {
            case 0:
                NaiseWelcomeOrbit(theme: theme)
            case 1:
                NaiseWelcomeFeatureArt(theme: theme)
            default:
                NaiseWelcomeSocialArt(theme: theme)
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .id(page)
        .accessibilityHidden(true)
    }

    private var pageCopy: some View {
        VStack(spacing: 10) {
            if page == 0 {
                Text("NAISE+")
                    .font(.system(size: 52, weight: .bold))
                    .tracking(-2.8)
                    .foregroundStyle(theme.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(page == 0 ? "Every frame. Elevated." :
                    page == 1 ? "Clarity in every detail." : "Made for sharing.")
                .font(.system(size: 29, weight: .semibold))
                .tracking(-0.75)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.87)
                .accessibilityAddTraits(.isHeader)
            Text(page == 0 ? "Enhance your videos. Share them beautifully." :
                    page == 1 ? "Choose your resolution, frame rate and enhancements." :
                    "Choose your platform and export a video optimized for it.")
                .font(.system(size: 16))
                .foregroundStyle(theme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 315)
        }
        .frame(maxWidth: .infinity)
        .opacity(page != 0 || reduceMotion || introStarted ? 1 : 0)
        .offset(y: page != 0 || reduceMotion || introStarted ? 0 : 12)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.85).delay(0.55), value: introStarted)
        .id(page)
    }

    private var footer: some View {
        VStack(spacing: 17) {
            Button {
                if page == 2 { onFinish() } else { go(to: page + 1) }
            } label: {
                HStack(spacing: 10) {
                    Text(page == 0 ? "Get Started" : page == 1 ? "Continue" : "Start Enhancing")
                    Image(systemName: "arrow.right")
                }
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.onMetal)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background {
                    Capsule().fill(theme.metalGradient)
                        .overlay { Capsule().strokeBorder(theme.highlight, lineWidth: 1) }
                        .shadow(color: theme.cardShadow, radius: 10, y: 5)
                }
            }
            .buttonStyle(NaisePressStyle())
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule()
                        .fill(index == page ? theme.ink : theme.secondary.opacity(0.36))
                        .frame(width: index == page ? 22 : 6, height: 6)
                }
            }
            .accessibilityLabel("Introduction page \(page + 1) of 3")
        }
    }

    private func go(to next: Int) {
        guard (0..<3).contains(next) else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            page = next
        }
    }
}

/// The original lens artwork is masked out of the adaptive icon image.
/// Its three sections assemble once; the finished lens is a seamless image.
private struct NaiseWelcomeOrbit: View {
    let theme: NaiseTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assembled = false
    @State private var joined = false

    private var shown: Bool { reduceMotion || assembled }

    var body: some View {
        GeometryReader { geo in
            let d = max(1, min(geo.size.width, geo.size.height))
            ZStack {
                halo(diameter: d)
                NaisePlatinumOrbitRing(theme: theme, diameter: d * 0.92,
                                       tilt: 52, angle: -27, delay: 0, assembled: shown, reduceMotion: reduceMotion)
                NaisePlatinumOrbitRing(theme: theme, diameter: d * 0.85,
                                       tilt: -48, angle: 42, delay: 0.13, assembled: shown, reduceMotion: reduceMotion)
                NaisePlatinumOrbitRing(theme: theme, diameter: d * 0.71,
                                       tilt: 58, angle: 89, delay: 0.24, assembled: shown, reduceMotion: reduceMotion)
                logo(diameter: d * 0.74)
                NaiseWelcomeGlint(theme: theme, diameter: d, assembled: shown, reduceMotion: reduceMotion)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .task {
            if reduceMotion { assembled = true; joined = true; return }
            do {
                try await Task.sleep(nanoseconds: 70_000_000)
                try Task.checkCancellation()
                assembled = true
                // Replace the assembled fragments with the exact, continuous lens
                // after their motion so no mask seams remain.
                try await Task.sleep(nanoseconds: 1_750_000_000)
                try Task.checkCancellation()
                joined = true
            } catch { }
        }
        .accessibilityHidden(true)
    }

    private func halo(diameter: CGFloat) -> some View {
        Circle()
            .fill(RadialGradient(colors: [theme.accent.opacity(0.30), theme.accent.opacity(0.08), .clear],
                                 center: .center, startRadius: 0, endRadius: diameter * 0.47))
            .frame(width: diameter, height: diameter)
            .scaleEffect(shown ? 1 : 0.15)
            .opacity(shown ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 2.1), value: shown)
    }

    private func lensArtwork(diameter: CGFloat) -> some View {
        Image("NaiseWelcomeLogo")
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
            .frame(width: diameter, height: diameter)
            .mask { NaiseWelcomeLensOutline().fill(.white) }
    }

    private func logo(diameter: CGFloat) -> some View {
        ZStack {
            if reduceMotion || joined {
                lensArtwork(diameter: diameter)
            } else {
                ForEach(0..<3, id: \.self) { index in
                    let direction = (-90.0 + Double(index) * 120.0) * Double.pi / 180
                    lensArtwork(diameter: diameter)
                        .mask { NaiseWelcomeLensSector(index: index).fill(.white) }
                        .rotationEffect(.degrees(shown ? 0 : (index == 1 ? 115 : -115)))
                        .offset(x: shown ? 0 : CGFloat(cos(direction)) * diameter * 0.23,
                                y: shown ? 0 : CGFloat(sin(direction)) * diameter * 0.23)
                }
                .rotationEffect(.degrees(shown ? 0 : -105))
                .scaleEffect(shown ? 1 : 0.86)
                .animation(.timingCurve(0.18, 0.88, 0.24, 1, duration: 1.55), value: shown)
            }
        }
        .frame(width: diameter, height: diameter)
        .shadow(color: theme.cardShadow, radius: 13, y: 7)
        .accessibilityHidden(true)
    }
}

/// The three original lens discs, measured against the 1024 px adaptive
/// image. The square tile (and its decorative outer ring) is not rendered.
private struct NaiseWelcomeLensOutline: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius: CGFloat = 184.0 / 1024.0
        let centers: [(CGFloat, CGFloat)] = [(512, 404), (416, 568), (608, 568)]
        for (x, y) in centers {
            path.addEllipse(in: CGRect(
                x: rect.minX + (x / 1024 - radius) * rect.width,
                y: rect.minY + (y / 1024 - radius) * rect.height,
                width: 2 * radius * rect.width,
                height: 2 * radius * rect.height
            ))
        }
        return path
    }
}

/// Three non-overlapping radial pieces of the same source art.
private struct NaiseWelcomeLensSector: Shape {
    let index: Int

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = max(rect.width, rect.height) * 2
        let start = -150.0 + Double(index) * 120.0
        var path = Path()
        path.move(to: center)
        for step in 0...12 {
            let radians = (start + Double(step) * 10) * Double.pi / 180
            path.addLine(to: CGPoint(x: center.x + CGFloat(cos(radians)) * radius,
                                     y: center.y + CGFloat(sin(radians)) * radius))
        }
        path.closeSubpath()
        return path
    }
}

private struct NaisePlatinumOrbitRing: View {
    let theme: NaiseTheme
    let diameter: CGFloat
    let tilt: Double
    let angle: Double
    let delay: Double
    let assembled: Bool
    let reduceMotion: Bool

    var body: some View {
        Ellipse()
            .stroke(
                AngularGradient(colors: [.clear, theme.secondary.opacity(0.12),
                                         theme.accent.opacity(0.88), theme.ink.opacity(0.95),
                                         theme.secondary.opacity(0.18), .clear,
                                         theme.accent.opacity(0.92), theme.ink.opacity(0.25), .clear],
                                center: .center, startAngle: .zero, endAngle: .degrees(360)),
                style: StrokeStyle(lineWidth: 3.2, lineCap: .round)
            )
            .frame(width: diameter, height: diameter * 0.86)
            .rotation3DEffect(.degrees(assembled ? tilt : 76), axis: (x: 1, y: 0, z: 0))
            .rotationEffect(.degrees(assembled ? angle : angle - 165))
            .scaleEffect(assembled ? 1 : 0.28)
            .opacity(assembled ? 1 : 0)
            .shadow(color: theme.accent.opacity(0.20), radius: 5)
            .animation(reduceMotion ? nil : .timingCurve(0.16, 0.85, 0.25, 1, duration: 2.45).delay(delay), value: assembled)
    }
}

/// A single restrained light pass, not a flashing or indefinite animation.
private struct NaiseWelcomeGlint: View {
    let theme: NaiseTheme
    let diameter: CGFloat
    let assembled: Bool
    let reduceMotion: Bool

    var body: some View {
        Circle()
            .fill(theme.ink.opacity(0.98))
            .frame(width: 4, height: 4)
            .shadow(color: theme.accent.opacity(0.7), radius: 8)
            .offset(x: diameter * 0.36)
            .rotationEffect(.degrees(assembled ? -42 : -216))
            .opacity(assembled ? 0.88 : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 2.25).delay(0.3), value: assembled)
    }
}

private struct NaiseWelcomeFeatureArt: View {
    let theme: NaiseTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    private let features: [(String, String)] = [
        ("waveform", "Denoise"), ("sun.max", "HDR"),
        ("drop", "Vivid"), ("viewfinder", "Adaptive Sharpen")
    ]

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "sparkles")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(theme.onMetal)
                .frame(width: 104, height: 104)
                .background { Circle().fill(theme.metalGradient) }
                .shadow(color: theme.cardShadow, radius: 12, y: 7)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(features.indices, id: \.self) { index in
                    HStack(spacing: 6) {
                        Image(systemName: features[index].0).font(.system(size: 16))
                        Text(features[index].1).font(.system(size: 12, weight: .medium))
                            .lineLimit(1).minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity, minHeight: 43)
                    .background(theme.cardFillStrong, in: RoundedRectangle(cornerRadius: 15))
                    .opacity(reduceMotion || revealed ? 1 : 0)
                    .offset(y: reduceMotion || revealed ? 0 : 12)
                    .animation(reduceMotion ? nil : .spring(response: 0.55, dampingFraction: 0.82).delay(Double(index) * 0.10), value: revealed)
                }
            }
        }
        .frame(maxWidth: 300)
        .onAppear { revealed = true }
    }
}

private struct NaiseWelcomeSocialArt: View {
    let theme: NaiseTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "play.rectangle.on.rectangle")
                .font(.system(size: 58, weight: .light))
                .foregroundStyle(theme.ink)
                .frame(width: 125, height: 110)
                .background(theme.cardFillStrong, in: RoundedRectangle(cornerRadius: 28))
            HStack(spacing: 8) {
                ForEach(NaiseSocialPolicy.platforms.indices, id: \.self) { index in
                    NaisePlatformIcon(name: NaiseSocialPolicy.platforms[index])
                        .frame(width: 24, height: 24)
                        .foregroundStyle(theme.ink)
                        .frame(maxWidth: .infinity)
                        .frame(height: 49)
                        .background(theme.cardFillStrong, in: RoundedRectangle(cornerRadius: 13))
                        .opacity(reduceMotion || revealed ? 1 : 0)
                        .offset(y: reduceMotion || revealed ? 0 : 16)
                        .animation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.8).delay(Double(index) * 0.10), value: revealed)
                }
            }
        }
        .frame(maxWidth: 310)
        .onAppear { revealed = true }
    }
}


/// Short, non-network launch animation for already-onboarded users. The
/// full first-install walkthrough remains one-time. Returning from another
/// app does not create a new launch view or interrupt processing.
struct NaiseLaunchWelcome: View {
    let onFinish: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var theme: NaiseTheme { NaiseTheme(isDark: scheme == .dark) }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 18) {
                NaiseWelcomeOrbit(theme: theme)
                    .frame(width: min(310, geo.size.width * 0.78),
                           height: min(310, geo.size.height * 0.48))
                Text("NAISE+")
                    .font(.system(size: 48, weight: .bold))
                    .tracking(-2)
                    .foregroundStyle(theme.ink)
                Text("Every frame. Elevated.")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(theme.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                LinearGradient(colors: [theme.backgroundTop, theme.backgroundBottom],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Welcome to NAISE+")
        .task {
            do {
                try await Task.sleep(nanoseconds: reduceMotion ? 650_000_000 : 2_350_000_000)
                try Task.checkCancellation()
                if reduceMotion { onFinish() }
                else { withAnimation(.easeOut(duration: 0.22)) { onFinish() } }
            } catch { }
        }
    }
}
