import SwiftUI

/// Premium information for this sideloaded test build. It intentionally
/// performs no StoreKit transactions and does not change existing access.
struct NaisePremiumView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("naiseSeasonalBackground") private var seasonalMode = "auto"
    @State private var appeared = false
    /// Drives every looping animation; stays false when Reduce Motion is on.
    @State private var flowing = false
    @State private var notice: BillingNotice?

    private var theme: NaiseTheme { NaiseTheme(isDark: scheme == .dark) }

    private enum BillingNotice: String, Identifiable {
        case trial, restore
        var id: String { rawValue }
        var title: String {
            self == .trial ? "Free Trial Not Active" : "Restore Not Available"
        }
        var message: String {
            self == .trial
                ? "Subscriptions have not been activated in this test build. No payment will be taken, and you can continue using NAISE+."
                : "This test build is not connected to App Store subscriptions. There are no purchases to restore through this screen."
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 20) {
                    topBar
                    Spacer(minLength: 8)
                    crown
                    offer.naiseReveal(appeared, 1)
                    benefits.naiseReveal(appeared, 2)
                    Spacer(minLength: 12)
                    actions.naiseReveal(appeared, 3)
                }
                .padding(.horizontal, 26)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(minHeight: geometry.size.height)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
        .foregroundStyle(theme.ink)
        .background {
            ZStack {
                LinearGradient(colors: [theme.backgroundTop, theme.backgroundBottom],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [theme.backgroundSheen, .clear],
                               center: .top, startRadius: 0, endRadius: 340)
                glow(size: 460, strength: 0.16, from: CGSize(width: -150, height: -270),
                     to: CGSize(width: 110, height: -190), seconds: 9)
                glow(size: 420, strength: 0.11, from: CGSize(width: 170, height: 190),
                     to: CGSize(width: -120, height: 270), seconds: 12)
                NaiseSeasonalLayer(mode: seasonalMode, isDark: scheme == .dark,
                                   permitsMotion: notice == nil, gentle: false)
            }
            .ignoresSafeArea()
        }
        .onAppear {
            appeared = true
            flowing = !reduceMotion
        }
        .alert(item: $notice) { value in
            Alert(title: Text(value.title), message: Text(value.message), dismissButton: .default(Text("OK")))
        }
    }

    private var topBar: some View {
        HStack {
            Spacer(minLength: 44)
            Text("NAISE+ PRO")
                .font(.system(size: 13, weight: .semibold))
                .tracking(2.2)
                .frame(maxWidth: .infinity)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background { naiseRoundFill(theme) }
            }
            .buttonStyle(NaisePressStyle())
            .accessibilityLabel("Close Premium")
        }
    }

    /// Soft light drifting behind the glass. A gradient, not a blur, so it stays light on the GPU.
    private func glow(size: CGFloat, strength: Double, from: CGSize, to: CGSize, seconds: Double) -> some View {
        Circle()
            .fill(RadialGradient(colors: [Color.white.opacity(scheme == .dark ? strength : strength * 4), .clear],
                                 center: .center, startRadius: 0, endRadius: size / 2))
            .frame(width: size, height: size)
            .offset(flowing ? to : from)
            .animation(flowing ? .easeInOut(duration: seconds).repeatForever(autoreverses: true) : nil, value: flowing)
            .allowsHitTesting(false)
    }

    private var crown: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [theme.accent.opacity(0.34), .clear],
                                     center: .center, startRadius: 0, endRadius: 95))
                .frame(width: 190, height: 190)
                .scaleEffect(flowing ? 1.12 : 0.94)
                .animation(flowing ? .easeInOut(duration: 2.6).repeatForever(autoreverses: true) : nil, value: flowing)
            ForEach(0..<2, id: \.self) { index in
                Circle()
                    .stroke(theme.accent.opacity(0.42), lineWidth: 1)
                    .frame(width: 132, height: 132)
                    .scaleEffect(flowing ? 1.65 : 1)
                    .opacity(flowing ? 0 : 0.6)
                    .animation(flowing ? .easeOut(duration: 3.6).repeatForever(autoreverses: false)
                        .delay(Double(index) * 1.8) : nil, value: flowing)
            }
            // Light travelling around a glass ring.
            Circle()
                .fill(.ultraThinMaterial)
                .overlay { Circle().strokeBorder(theme.accent.opacity(0.20), lineWidth: 1) }
                .frame(width: 132, height: 132)
            Circle()
                .strokeBorder(AngularGradient(colors: [.clear, .clear, theme.accent.opacity(0.35), theme.ink, .clear],
                                              center: .center), lineWidth: 2)
                .frame(width: 132, height: 132)
                .rotationEffect(.degrees(flowing ? 360 : 0))
                .animation(flowing ? .linear(duration: 4.5).repeatForever(autoreverses: false) : nil, value: flowing)
            ZStack {
                Circle()
                    .fill(theme.metalGradient)
                    .overlay {
                        // Curved highlight that gives the disc depth.
                        Ellipse()
                            .fill(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.75 : 0.28), .clear],
                                                 startPoint: .top, endPoint: .bottom))
                            .frame(width: 74, height: 40)
                            .offset(y: -25)
                    }
                    .overlay { Circle().strokeBorder(theme.highlight, lineWidth: 1) }
                    .frame(width: 100, height: 100)
                    .naiseShine(Circle(), active: flowing)
                    .shadow(color: theme.cardShadow, radius: 15, y: 6)
                Image(systemName: "crown.fill")
                    .font(.system(size: 40, weight: .medium))
                    .foregroundStyle(theme.onMetal)
            }
            .offset(y: flowing ? -4 : 3)
            .animation(flowing ? .easeInOut(duration: 2.2).repeatForever(autoreverses: true) : nil, value: flowing)
            sparkle(size: 15, x: 72, y: -50, delay: 0)
            sparkle(size: 10, x: -76, y: -26, delay: 0.7)
            sparkle(size: 12, x: -56, y: 58, delay: 1.3)
        }
        .frame(height: 164)
        .scaleEffect(appeared || reduceMotion ? 1 : 0.6)
        .opacity(appeared || reduceMotion ? 1 : 0)
        .animation(reduceMotion ? nil : .spring(response: 0.75, dampingFraction: 0.66), value: appeared)
        .accessibilityHidden(true)
    }

    private func sparkle(size: CGFloat, x: CGFloat, y: CGFloat, delay: Double) -> some View {
        Image(systemName: "sparkle")
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(theme.ink)
            .scaleEffect(flowing ? 1 : 0.4)
            .opacity(flowing ? 0.95 : 0.2)
            .animation(flowing ? .easeInOut(duration: 1.5).repeatForever(autoreverses: true).delay(delay) : nil, value: flowing)
            .offset(x: x, y: y)
    }

    private var offer: some View {
        VStack(spacing: 8) {
            Text("Unlock your creativity.")
                .font(.system(size: 32, weight: .bold))
                .tracking(-0.8)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.80)
                .accessibilityAddTraits(.isHeader)
            Text("RM9.90")
                .font(.system(size: 54, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.75)
                .foregroundStyle(LinearGradient(colors: [theme.ink, theme.ink.opacity(0.62)],
                                                startPoint: .top, endPoint: .bottom))
            Text("per month after free trial")
                .font(.subheadline)
                .foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: 16) {
            benefit("Premium enhancement", order: 0)
            benefit("Social media optimization", order: 1)
            benefit("No ads or watermark", order: 2)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.13 : 0.55),
                                                      .white.opacity(scheme == .dark ? 0.02 : 0.15)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.50 : 1), theme.cardStrokeBottom,
                                                              .white.opacity(scheme == .dark ? 0.22 : 0.7)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
                }
                .shadow(color: theme.cardShadow, radius: 18, y: 10)
        }
    }

    private func benefit(_ title: String, order: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(theme.accent)
                .scaleEffect(appeared || reduceMotion ? 1 : 0.1)
                .animation(reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.5)
                    .delay(0.45 + Double(order) * 0.14), value: appeared)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 16, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Text("Preview only · Subscriptions are not active in this build.")
                .font(.footnote)
                .foregroundStyle(theme.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                notice = .trial
            } label: {
                Text("Start 3-Day Free Trial")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(theme.onMetal)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 54)
                    .background {
                        Capsule().fill(theme.metalGradient)
                            .overlay { Capsule().strokeBorder(theme.highlight, lineWidth: 1) }
                            .shadow(color: theme.cardShadow, radius: 9, y: 5)
                    }
            }
            .buttonStyle(NaisePressStyle())
            .naiseShine(Capsule(), active: flowing)
            Button {
                notice = .restore
            } label: {
                Text("Restore Purchases")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(theme.secondary)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
        }
    }
}
