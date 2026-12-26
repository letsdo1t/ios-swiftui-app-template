import AVFoundation
import Combine
import SwiftUI
import UIKit

/// Timing of the first-run intro, in seconds. Pure maths, so it can be tested.
enum NaiseIntroMotion {
    /// The glass film hands over to the drawn logo here.
    static let filmEnd = 2.5
    /// Everything has arrived.
    static let end = 8.95
    private static let revealStart = 2.55

    static func progress(_ time: Double, _ from: Double, _ to: Double) -> Double {
        min(1, max(0, (time - from) / (to - from)))
    }

    static func easeOut(_ x: Double) -> Double { 1 - pow(1 - x, 3) }

    static func easeInOut(_ x: Double) -> Double {
        x < 0.5 ? 4 * x * x * x : 1 - pow(2 - 2 * x, 3) / 2
    }

    static func mix(_ from: Double, _ to: Double, _ amount: Double) -> Double {
        from + (to - from) * amount
    }

    /// Share of the width that shows "After": a full sweep, back to compare,
    /// then a rest just past Malaysia with a barely moving line.
    static func line(at time: Double) -> Double {
        let t = time - revealStart
        if t < 2.8 { return easeInOut(progress(t, 0.7, 2.8)) }
        if t < 4.4 { return mix(1, 0.34, easeInOut(progress(t, 3.1, 4.4))) }
        let rest = mix(0.34, 0.87, easeInOut(progress(t, 4.5, 5.6)))
        return rest + sin(max(0, t - 5.6) * 0.9) * 0.02
    }

    /// Progress measured from the start of the before/after part.
    static func reveal(_ time: Double, _ from: Double, _ to: Double) -> Double {
        progress(time - revealStart, from, to)
    }
}

/// One clock for the film and the drawn parts, so the logo never jumps.
/// It follows the player, and carries on alone if the film cannot play.
@MainActor
final class NaiseIntroClock: ObservableObject {
    let player: AVPlayer?
    private(set) var time = 0.0
    private var lastTick: Date?
    private var stalled = 0.0

    init() {
        if let url = Bundle.main.url(forResource: "NaiseIntroGlass", withExtension: "mp4") {
            let film = AVPlayer(url: url)
            film.isMuted = true
            film.actionAtItemEnd = .pause
            film.allowsExternalPlayback = false
            film.preventsDisplaySleepDuringVideoPlayback = false
            player = film
        } else {
            player = nil
        }
    }

    /// The film may start only once its first frame is on screen. Starting earlier
    /// can be ignored by iOS, which left the glass standing still.
    private var onScreen = false
    private var wanted = false

    func play() {
        wanted = true
        startIfReady()
    }

    func filmAppeared() {
        guard !onScreen else { return }
        onScreen = true
        stalled = 0
        startIfReady()
    }

    private func startIfReady() {
        guard wanted, onScreen, time < NaiseIntroMotion.filmEnd,
              let player, player.timeControlStatus == .paused else { return }
        player.play()
    }

    func pause() {
        wanted = false
        player?.pause()
    }

    func finish() {
        time = max(time, NaiseIntroMotion.end)
        pause()
    }

    func tick(_ now: Date) -> Double {
        let step = min(0.05, max(0, now.timeIntervalSince(lastTick ?? now)))
        lastTick = now
        guard time < NaiseIntroMotion.filmEnd else {
            time += step
            return time
        }
        let film = player?.currentTime().seconds ?? 0
        if film.isFinite, film > time {
            time = film
            stalled = 0
        } else {
            stalled += step
            startIfReady()
            // Only a film that truly cannot play is skipped, and then the whole of it.
            if player == nil || stalled > 4 { time = NaiseIntroMotion.filmEnd }
        }
        return time
    }
}

/// First-run intro: the glass logo cracks, spins, rejoins, then a line of light
/// turns a tired picture into a clear one. Entirely local: no account, network
/// request, Photos access or payment is needed to finish it.
struct NaiseIntroView: View {
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var clock = NaiseIntroClock()
    /// Share of the width chosen by the finger; nil while the line moves itself.
    @State private var dragged: Double?
    /// This touch only skipped the opening, so it must not grab the line.
    @State private var touchSkips = false
    @State private var touching = false

    private var still: Bool { reduceMotion || voiceOver }

    var body: some View {
        GeometryReader { safe in
            let top = safe.safeAreaInsets.top
            GeometryReader { full in
                TimelineView(.animation(paused: still)) { context in
                    stage(time: still ? NaiseIntroMotion.end : clock.tick(context.date),
                          size: full.size, top: top)
                }
            }
            .ignoresSafeArea()
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden()
        .onAppear { if still { clock.finish() } else { clock.play() } }
        .onDisappear { clock.pause() }
        .onChange(of: still) { _, now in if now { clock.finish() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !still { clock.play() }
        }
    }

    private func stage(time: Double, size: CGSize, top: CGFloat) -> some View {
        let share = dragged ?? NaiseIntroMotion.line(at: time)
        return ZStack {
            NaiseIntroPictures(time: time, share: share, size: size)
            NaiseIntroLine(time: time, share: share, size: size, dragging: dragged != nil)
            NaiseIntroLabels(time: time, share: share, size: size, top: top)
            NaiseIntroCopy(time: time)
            NaiseIntroLogo(time: time, size: size)
            if time < NaiseIntroMotion.filmEnd, let player = clock.player {
                NaiseIntroFilm(player: player, onFirstFrame: clock.filmAppeared)
                    .opacity(1 - NaiseIntroMotion.progress(time, 2.28, NaiseIntroMotion.filmEnd))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            Color.clear
                .contentShape(Rectangle())
                .gesture(touch(width: size.width))
                .accessibilityHidden(true)
            startButton(time: time)
            skipButton(time: time, top: top)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    /// A tap during the opening jumps to the finished screen; a drag moves the line.
    private func touch(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !touching {
                    touching = true
                    touchSkips = !still && clock.time < 5.4
                    clock.finish()
                }
                if touchSkips, abs(value.translation.width) < 12 { return }
                touchSkips = false
                dragged = min(0.97, max(0.03, Double(value.location.x / max(1, width))))
            }
            .onEnded { _ in
                touching = false
                touchSkips = false
            }
    }

    private func startButton(time: Double) -> some View {
        let shown = NaiseIntroMotion.easeOut(NaiseIntroMotion.reveal(time, 3.3, 4))
        return VStack {
            Spacer()
            Button(action: onFinish) {
                Text("Get Started")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color(white: 0.04))
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .background {
                        Capsule()
                            .fill(LinearGradient(colors: [Color(white: 0.97), Color(white: 0.78), Color(white: 0.63)],
                                                 startPoint: .top, endPoint: .bottom))
                            .overlay { Capsule().strokeBorder(.white.opacity(0.7), lineWidth: 1) }
                            .shadow(color: .black.opacity(0.45), radius: 13, y: 10)
                    }
            }
            .buttonStyle(NaisePressStyle())
            .frame(maxWidth: 440)
            .padding(.horizontal, 26)
            .padding(.bottom, 44)
        }
        .opacity(shown)
        .offset(y: (1 - shown) * 18)
        .allowsHitTesting(shown > 0.5)
    }

    /// Only during the glass opening; it leaves before "Before" takes the corner.
    @ViewBuilder
    private func skipButton(time: Double, top: CGFloat) -> some View {
        let shown = NaiseIntroMotion.progress(time, 0.2, 0.5) * (1 - NaiseIntroMotion.progress(time, 2.2, 2.5))
        if shown > 0 {
            VStack {
                HStack {
                    Spacer()
                    Button(action: onFinish) {
                        Text("Skip")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(minWidth: 60, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.top, top + 3)
                Spacer()
            }
            .opacity(shown)
        }
    }
}

/// The same view of Earth twice; the clear one is uncovered from the left.
private struct NaiseIntroPictures: View {
    let time: Double
    let share: Double
    let size: CGSize

    var body: some View {
        let zoom = NaiseIntroMotion.mix(1.16, 1, NaiseIntroMotion.easeInOut(NaiseIntroMotion.progress(time, 2, 7.1)))
        let veil = 1 - NaiseIntroMotion.easeInOut(NaiseIntroMotion.progress(time, 2.3, 3.15))
        ZStack {
            picture("NaiseIntroBefore", zoom: zoom)
            picture("NaiseIntroAfter", zoom: zoom)
                .mask(alignment: .leading) {
                    Rectangle().frame(width: max(0, size.width * CGFloat(share)))
                }
            RadialGradient(colors: [Color(red: 0.047, green: 0.051, blue: 0.067).opacity(0.72),
                                    Color(red: 0.02, green: 0.024, blue: 0.031).opacity(0.94)],
                           center: UnitPoint(x: 0.5, y: 0.44), startRadius: 0, endRadius: size.height * 0.62)
                .opacity(veil)
        }
        .accessibilityHidden(true)
    }

    private func picture(_ name: String, zoom: Double) -> some View {
        Image(name)
            .resizable()
            .scaledToFill()
            .frame(width: size.width, height: size.height)
            .scaleEffect(zoom, anchor: UnitPoint(x: 0.5, y: 0.43))
            .frame(width: size.width, height: size.height)
            .clipped()
    }
}

private struct NaiseIntroLine: View {
    let time: Double
    let share: Double
    let size: CGSize
    let dragging: Bool

    var body: some View {
        let x: CGFloat = size.width * CGFloat(share)
        let sweep: Double = dragging ? 0 : NaiseIntroMotion.reveal(time, 0.7, 1) - NaiseIntroMotion.reveal(time, 2.4, 2.8)
        ZStack {
            LinearGradient(colors: [.clear, .white.opacity(0.2)], startPoint: .leading, endPoint: .trailing)
                .frame(width: 120, height: size.height)
                .position(x: x - 60, y: size.height / 2)
                .opacity(sweep)
            Rectangle()
                .fill(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.12),
                                             .init(color: .white, location: 0.88), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 2, height: size.height)
                .shadow(color: .white.opacity(0.6), radius: 11)
                .position(x: x, y: size.height / 2)
            handle
                .position(x: x, y: size.height * 0.442)
        }
        .opacity(NaiseIntroMotion.reveal(time, 0.5, 0.8))
        .accessibilityHidden(true)
    }

    private var handle: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.left")
            Image(systemName: "chevron.right")
        }
        .font(.system(size: 14, weight: .bold))
        .foregroundStyle(Color(white: 0.07))
        .frame(width: 46, height: 46)
        .background(Color(white: 0.965).opacity(0.94), in: Circle())
        .shadow(color: .black.opacity(0.4), radius: 10, y: 6)
    }
}

private struct NaiseIntroChip: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 13)
            .frame(height: 36)
            .background(Color(red: 0.08, green: 0.082, blue: 0.1).opacity(0.62), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 1) }
    }
}

private struct NaiseIntroLabels: View {
    let time: Double
    let share: Double
    let size: CGSize
    let top: CGFloat

    var body: some View {
        // Each label leaves before the line reaches it.
        let unit = share * 390
        let shown = NaiseIntroMotion.reveal(time, 0.3, 0.7)
        let after = min(1, max(0, (unit - 70) / 40)) * shown
        let before = min(1, max(0, (300 - unit) / 40)) * shown
        VStack {
            HStack {
                NaiseIntroChip(title: "After")
                    .opacity(after)
                Spacer()
                NaiseIntroChip(title: "Before")
                    .opacity(before)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, top + 7)
        .accessibilityHidden(true)
    }
}

private struct NaiseIntroCopy: View {
    let time: Double

    private static let first = ["Denoise", "HDR", "Vivid", "Sharpen"]
    private static let second = ["Auto AI Interframe"]

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(stops: [.init(color: .clear, location: 0),
                                   .init(color: Color(red: 0.024, green: 0.027, blue: 0.047).opacity(0.62), location: 0.45),
                                   .init(color: Color(red: 0.024, green: 0.027, blue: 0.047).opacity(0.93), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 560)
                .opacity(NaiseIntroMotion.reveal(time, 0.5, 1.5))
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                chipRow(Self.first, from: 0)
                chipRow(Self.second, from: Self.first.count)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 222)
            Text("Clarity in every detail.")
                .font(.system(size: 33, weight: .semibold))
                .tracking(-1.15)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(.white)
                .padding(.horizontal, 24)
                .modifier(NaiseIntroRise(amount: NaiseIntroMotion.reveal(time, 2.9, 3.6), distance: 18))
                .padding(.bottom, 162)
                .accessibilityAddTraits(.isHeader)
            Text("Drag to see the difference.")
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.8))
                .modifier(NaiseIntroRise(amount: NaiseIntroMotion.reveal(time, 3.1, 3.8), distance: 18))
                .padding(.bottom, 120)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private func chipRow(_ names: [String], from offset: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(names.indices, id: \.self) { index in
                let start = 1.05 + Double(index + offset) * 0.3
                NaiseIntroChip(title: names[index])
                    .modifier(NaiseIntroRise(amount: NaiseIntroMotion.reveal(time, start, start + 0.55), distance: 12))
            }
        }
    }
}

private struct NaiseIntroRise: ViewModifier {
    let amount: Double
    let distance: CGFloat

    func body(content: Content) -> some View {
        let shown = NaiseIntroMotion.easeOut(amount)
        content.opacity(shown).offset(y: (1 - shown) * distance)
    }
}

/// Takes over from the film at the same place and size, then settles beside the name.
private struct NaiseIntroLogo: View {
    let time: Double
    let size: CGSize

    var body: some View {
        // The film is 390 x 840.67 points before it fills the screen, with the
        // 200 point logo 48.2 points above its middle (measured on its last frame).
        let fill: CGFloat = max(size.width / 390, size.height / 840.67)
        let start = CGPoint(x: size.width / 2, y: size.height / 2 - 48.2 * fill)
        let end = CGPoint(x: size.width / 2 - 62, y: size.height - 342)
        let move = NaiseIntroMotion.easeInOut(NaiseIntroMotion.progress(time, 2.5, 3.45))
        let name = NaiseIntroMotion.easeOut(NaiseIntroMotion.progress(time, 3.25, 3.8))
        ZStack {
            Image("NaiseIntroLogo")
                .resizable()
                .frame(width: 200, height: 200)
                .scaleEffect(NaiseIntroMotion.mix(fill, 0.2, move))
                .position(x: NaiseIntroMotion.mix(start.x, end.x, move),
                          y: NaiseIntroMotion.mix(start.y, end.y, move))
                .opacity(time > 2.15 ? 1 : 0)
                .accessibilityHidden(true)
            Text("NAISE+")
                .font(.system(size: 33, weight: .bold))
                .tracking(-1.5)
                .foregroundStyle(.white)
                .fixedSize()
                .frame(width: 160, height: 40, alignment: .leading)
                .offset(x: (1 - name) * -14)
                .position(x: size.width / 2 - 32 + 80, y: end.y)
                .opacity(NaiseIntroMotion.progress(time, 3.25, 3.7))
        }
    }
}

private struct NaiseIntroFilm: UIViewRepresentable {
    let player: AVPlayer
    let onFirstFrame: @MainActor () -> Void

    @MainActor final class Coordinator {
        var observation: NSKeyValueObservation?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> NaisePlayerUIView {
        let view = NaisePlayerUIView()
        // The film's own corner colour, so the wait for its first frame is unseen.
        view.backgroundColor = UIColor(red: 15 / 255, green: 16 / 255, blue: 19 / 255, alpha: 1)
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        let appeared = onFirstFrame
        context.coordinator.observation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor in appeared() }
        }
        return view
    }

    func updateUIView(_ view: NaisePlayerUIView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    static func dismantleUIView(_ view: NaisePlayerUIView, coordinator: Coordinator) {
        coordinator.observation?.invalidate()
        view.playerLayer.player = nil
    }
}

/// Shown on every launch: the same glass logo cracks, spins and rejoins, then the app opens.
/// A tap skips it. Nothing here touches the network or stops processing.
struct NaiseLaunchWelcome: View {
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var clock = NaiseIntroClock()
    @State private var finished = false

    private var still: Bool { reduceMotion || voiceOver }

    var body: some View {
        GeometryReader { full in
            TimelineView(.animation(paused: still)) { context in
                picture(time: still ? NaiseIntroMotion.filmEnd : clock.tick(context.date), size: full.size)
            }
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture { finish() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Welcome to NAISE+")
        .onAppear { if !still { clock.play() } }
        .onDisappear { clock.pause() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !still { clock.play() }
        }
        .task {
            // Also the safety net if the film cannot run.
            try? await Task.sleep(for: .milliseconds(still ? 650 : 8000))
            if !Task.isCancelled { finish() }
        }
    }

    private func picture(time: Double, size: CGSize) -> some View {
        let over: Bool = time >= NaiseIntroMotion.filmEnd + 0.15
        let filmShare: Double = 1 - NaiseIntroMotion.progress(time, 2.28, NaiseIntroMotion.filmEnd)
        return ZStack {
            Color(red: 0.059, green: 0.063, blue: 0.075)
            NaiseLaunchLogo(size: size).opacity(time > 2.15 ? 1 : 0)
            if time < NaiseIntroMotion.filmEnd, let player = clock.player {
                NaiseIntroFilm(player: player, onFirstFrame: clock.filmAppeared)
                    .opacity(filmShare)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: over) { _, now in if now { finish() } }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        clock.pause()
        if reduceMotion { onFinish() } else { withAnimation(.easeOut(duration: 0.22)) { onFinish() } }
    }
}

private struct NaiseLaunchLogo: View {
    let size: CGSize

    var body: some View {
        // Same place and size as the last frame of the film.
        let fill: CGFloat = max(size.width / 390, size.height / 840.67)
        Image("NaiseIntroLogo")
            .resizable()
            .frame(width: 200 * fill, height: 200 * fill)
            .position(x: size.width / 2, y: size.height / 2 - 48.2 * fill)
    }
}
