import SwiftUI

/// Premium information for this sideloaded test build. It intentionally
/// performs no StoreKit transactions and does not change existing access.
struct NaisePremiumView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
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
                    offer
                    benefits
                    Spacer(minLength: 12)
                    actions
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
            }
            .ignoresSafeArea()
        }
        .onAppear { appeared = true }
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

    private var crown: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [theme.accent.opacity(0.28), .clear],
                                     center: .center, startRadius: 0, endRadius: 80))
                .frame(width: 164, height: 164)
            Circle()
                .strokeBorder(theme.accent.opacity(0.26), lineWidth: 1)
                .frame(width: 132, height: 132)
            Circle()
                .fill(theme.metalGradient)
                .overlay { Circle().strokeBorder(theme.highlight, lineWidth: 1) }
                .frame(width: 100, height: 100)
                .shadow(color: theme.cardShadow, radius: 15, y: 6)
            Image(systemName: "crown.fill")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(theme.onMetal)
        }
        .scaleEffect(appeared || reduceMotion ? 1 : 0.76)
        .opacity(appeared || reduceMotion ? 1 : 0)
        .animation(reduceMotion ? nil : .spring(response: 0.7, dampingFraction: 0.8), value: appeared)
        .accessibilityHidden(true)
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
            Text("per month after free trial")
                .font(.subheadline)
                .foregroundStyle(theme.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: 16) {
            benefit("Premium enhancement")
            benefit("Social media optimization")
            benefit("No ads or watermark")
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(theme.cardFill)
                .overlay {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [theme.cardStrokeTop, theme.cardStrokeBottom],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 1)
                }
        }
    }

    private func benefit(_ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(theme.accent)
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
