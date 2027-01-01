import SwiftUI
import StoreKit

struct DonationView: View {
    /// When presented from onboarding the flow sits on a FIXED dark cinematic
    /// backdrop, so the sheet is pinned dark to avoid a bright-white flash at the
    /// end of the dark onboarding regardless of the chosen theme. From Settings /
    /// Home it honors the resolved Steddi theme like every other sheet.
    let fromOnboarding: Bool

    @Environment(\.dismiss) private var dismiss
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue
    @AppStorage("accentColor") private var accentColor: String = SteddiTheme.AccentOption.lavender.rawValue

    // StoreKit product IDs — configure in App Store Connect
    private static let tipProductIDs = [
        "com.steddi.tip.small",
        "com.steddi.tip.medium",
        "com.steddi.tip.large"
    ]

    @State private var products: [Product]
    @State private var isLoadingProducts: Bool
    @State private var purchaseInProgress = false
    @State private var purchaseFailed = false
    @State private var showThankYou = false

    /// Setup passes the tips it has already loaded, so the page opens complete.
    init(fromOnboarding: Bool = false, products: [Product] = []) {
        self.fromOnboarding = fromOnboarding
        _products = State(initialValue: products)
        _isLoadingProducts = State(initialValue: products.isEmpty)
    }

    static func loadTips() async -> [Product] {
        (try? await Product.products(for: tipProductIDs)) ?? []
    }

    /// A presented sheet gets its own presentation context and does not reliably
    /// inherit the presenter's `.preferredColorScheme`, so pin the app theme here
    /// too (mirrors SettingsView/CommuteListView). From onboarding we force dark
    /// so the final beat doesn't flash white after the dark cinematic flow.
    private var resolvedColorScheme: ColorScheme? {
        fromOnboarding ? .dark : (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    // The Steddi surface/text tokens are resolved by `ThemeEngine` from the app
    // theme, NOT by the pinned SwiftUI `colorScheme` — so pinning `.dark` alone
    // would still let a light-resolved theme paint a bright sheet at the end of
    // the dark onboarding. From onboarding we therefore drive the sheet's surface
    // and copy from the SAME fixed dark tokens the onboarding cards use, so the
    // final beat stays dark in every theme; from Settings/Home we use the
    // adaptive theme tokens like every other sheet.
    private var sheetSurface: Color {
        fromOnboarding ? SteddiTheme.onboardingCardFallbackFill : SteddiTheme.surfacePrimary
    }
    private var sheetTextPrimary: Color {
        fromOnboarding ? SteddiTheme.onboardingTextPrimary : SteddiTheme.textPrimary
    }
    private var sheetTextSecondary: Color {
        fromOnboarding ? SteddiTheme.onboardingTextSecondary : SteddiTheme.textSecondary
    }
    /// Opacity of the white wash that forms the onboarding tip row over the dark
    /// sheet surface. Single source of truth shared by the rendered `tipRowFill`
    /// and the `sheetPriceColor` contrast math, so the two can't drift.
    private static let onboardingTipWash = 0.1
    /// Tip-row fill: a faint light wash on the dark onboarding surface (matching
    /// the onboarding cards), the adaptive elevated surface elsewhere.
    private var tipRowFill: Color {
        fromOnboarding ? Color.white.opacity(Self.onboardingTipWash) : SteddiTheme.surfaceSecondary
    }
    /// The composited onboarding tip-row surface as an `RGBColor` — the `tipRowFill`
    /// white wash drawn source-over `sheetSurface` (the fixed-dark
    /// `onboardingCardFallbackFill`). Derived from the SAME tokens the row is drawn
    /// with (`onboardingCardFallbackFillRGB` + `onboardingTipWash`) so the price
    /// contrast math is pinned to the actual render and can't desync if either
    /// token is retuned.
    private var onboardingTipRowFillRGB: RGBColor {
        let f = Self.onboardingTipWash
        let base = SteddiTheme.onboardingCardFallbackFillRGB
        return RGBColor(f + (1 - f) * base.r, f + (1 - f) * base.g, f + (1 - f) * base.b)
    }
    /// Accent for the large decorative icons (header cup, thank-you heart). On the
    /// fixed-dark onboarding sheet use the raw brand hue (`accentBrand`) — `accent`
    /// is luminance-shifted for the *theme* surface (which may be light), so it
    /// could darken against the dark sheet. These are large glyphs where contrast
    /// is carried by size, so the raw hue is fine (per the theme usage rule).
    /// Elsewhere use the surface-aware text-safe `accent`.
    private var sheetAccent: Color {
        fromOnboarding ? SteddiTheme.accentBrand : SteddiTheme.accent
    }
    /// Color for the tip PRICE — value text, not a large glyph. On the onboarding
    /// sheet the tip row is `white.opacity(0.1)` composited over the fixed-dark
    /// `onboardingCardFallbackFill`, a near-black (~L0.036) surface. The raw
    /// `accentBrand` mid-tone hue lands sub-AA there (5 of 6 accents 3.5–4.2:1),
    /// so size the price against the ROW it actually sits on: `legibleText`
    /// lightens the brand accent toward white by the minimal amount that clears
    /// the semantic text target, preserving the accent hue (the price still reads
    /// as the brand color rather than flattening to white). Off onboarding the
    /// adaptive `accent` already sits on the live theme surface, so reuse it.
    private var sheetPriceColor: Color {
        guard fromOnboarding else { return SteddiTheme.accent }
        // Size the price against the SAME composited row it actually sits on
        // (`tipRowFill` over `sheetSurface`), derived from the shared tokens so it
        // can't drift if `onboardingCardFallbackFill` or the wash is retuned.
        return SteddiTheme.legibleText(
            SteddiTheme.currentAccentOption.rgb,
            onSurface: onboardingTipRowFillRGB
        ).color
    }

    var body: some View {
        let _ = accentColor // force a re-render when the accent changes
        return NavigationStack {
            VStack(spacing: 28) {
                Spacer()

                // Header
                VStack(spacing: 12) {
                    Image(systemName: "cup.and.saucer.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(sheetAccent)

                    Text("Support Steddi")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(sheetTextPrimary)

                    Text("Steddi is free. No ads, no subscriptions, no data selling. Just a tool that works for you.")
                        .font(.body)
                        .foregroundStyle(sheetTextSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                // Tip amounts
                if showThankYou {
                    VStack(spacing: 8) {
                        Image(systemName: "heart.fill")
                            .font(.largeTitle)
                            .foregroundStyle(sheetAccent)
                        Text("Thank you!")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(sheetTextPrimary)
                    }
                    .transition(.scale.combined(with: .opacity))
                } else {
                    VStack(spacing: 12) {
                        if isLoadingProducts {
                            ProgressView("Loading tips")
                                .tint(sheetTextSecondary)
                                .foregroundStyle(sheetTextSecondary)
                        } else if products.isEmpty {
                            Text("Tips can't be loaded right now.")
                                .font(.body)
                                .foregroundStyle(sheetTextSecondary)
                            tipButton(label: "Try again", price: "") {
                                Task { await loadProducts() }
                            }
                        } else {
                            ForEach(products.sorted(by: { $0.price < $1.price })) { product in
                                tipButton(label: product.displayName, price: product.displayPrice) {
                                    Task { await purchase(product) }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 40)
                }

                Spacer()

                // Dismiss
                Button("Maybe later") {
                    dismiss()
                }
                .font(.body)
                .foregroundStyle(sheetTextSecondary)
                .padding(.bottom, 32)
                .opacity(showThankYou ? 0 : 1)
                .disabled(showThankYou)
                .accessibilityHidden(showThankYou)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(sheetSurface.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(sheetTextSecondary)
                    }
                }
            }
            .task {
                if products.isEmpty { await loadProducts() }
            }
            .alert("The tip didn't go through", isPresented: $purchaseFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check your connection and try again.")
            }
        }
        // Cap Dynamic Type at the app-wide ceiling (.accessibility3 ==
        // SteddiTheme.dynamicTypeCeiling / .accessibilityExtraLarge), matching every
        // other onboarding beat. DonationView is presented as a sheet and inherits
        // no ceiling, so without this its `.title2`/`.body` copy and the tip rows
        // scaled unbounded to AX5 — the header/body wrapped/overflowed and the tip
        // rows clipped both the label and the price.
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .preferredColorScheme(resolvedColorScheme)
    }

    private func tipButton(label: String, price: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label)
                    .font(.body.weight(.medium))
                    .foregroundStyle(sheetTextPrimary)
                    // The label yields room first so the row degrades gracefully at
                    // the capped max Dynamic Type instead of clipping both texts.
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer()
                // Price in a surface-legible accent so the tappable amount reads
                // as the action (not a link-blue default) AND clears AA on the
                // dark tip row — see `sheetPriceColor`. The price never shrinks
                // (`fixedSize`) so the amount stays fully readable; the label gives
                // up width for it.
                Text(price)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(sheetPriceColor)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(tipRowFill, in: RoundedRectangle(cornerRadius: SteddiTheme.radiusButton))
        }
        // `.plain` so the label/price keep their explicit theme colors instead of
        // the default button tint painting them link-blue.
        .buttonStyle(.plain)
        .disabled(purchaseInProgress)
    }

    private func loadProducts() async {
        isLoadingProducts = true
        defer { isLoadingProducts = false }
        products = await Self.loadTips()
    }

    private func purchase(_ product: Product) async {
        purchaseInProgress = true
        defer { purchaseInProgress = false }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                // Only deliver + finish a *verified* transaction. Tips are
                // consumables, so StoreKit keeps the transaction in the queue
                // (and re-delivers it via Transaction.updates on every launch)
                // until we call finish() — do it after recording the thank-you.
                if case .verified(let transaction) = verification {
                    await transaction.finish()
                    withAnimation {
                        showThankYou = true
                    }
                    // Auto-dismiss after showing thanks
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        dismiss()
                    }
                }
            case .userCancelled, .pending:
                break
            @unknown default:
                break
            }
        } catch {
            purchaseFailed = true
        }
    }
}

/// Finishes any tip transactions that StoreKit delivers out-of-band — e.g. a
/// purchase that completed while the sheet was closed, an Ask-to-Buy approval,
/// or a transaction left unfinished by a prior version. Without a live
/// `Transaction.updates` listener these consumables would otherwise sit in the
/// queue forever and re-deliver on every launch. Started once at app launch.
enum TipTransactionObserver {
    private static var task: Task<Void, Never>?

    static func start() {
        guard task == nil else { return }
        task = Task.detached {
            for await update in Transaction.updates {
                guard case .verified(let transaction) = update else { continue }
                // Tips are consumables with nothing to unlock; just finalize so
                // the transaction leaves the queue and stops re-delivering.
                await transaction.finish()
            }
        }
    }
}

#Preview {
    DonationView()
}
