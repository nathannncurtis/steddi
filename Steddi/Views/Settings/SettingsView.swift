import SwiftUI
import SwiftData

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(OfflineCacheService.self) private var downloads: OfflineCacheService?
    @Environment(\.savedDataIsClosed) private var savedDataIsClosed

    @AppStorage("steddi.voiceGuidanceEnabled") private var voiceGuidanceEnabled: Bool = true
    @AppStorage("steddi.units") private var units: String = MeasurementUnit.miles.rawValue
    @AppStorage("steddi.hapticLevel") private var hapticLevel: String = HapticLevel.dynamic.rawValue
    @AppStorage("accentColor") private var accentColor: String = SteddiTheme.AccentOption.lavender.rawValue

    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue
    // Five booleans under their own keys: read once here, saved by ThemeEngine on change.
    @State private var dynamicComponents = DynamicThemeComponents.load()
    @AppStorage("steddi.passengerMode") private var passengerMode: Bool = false
    @AppStorage("steddi.accessibilityMode") private var accessibilityMode: Bool = false

    @AppStorage("steddi.showNowPlayingBar") private var showNowPlayingBar: Bool = true
    @AppStorage("steddi.voiceNavDuckingEnabled") private var voiceNavDuckingEnabled: Bool = true
    @AppStorage("steddi.alertDuckingEnabled") private var alertDuckingEnabled: Bool = true

    @AppStorage(CustomRoutingDefaultsKey.enabled) private var useCustomRouter: Bool = false

    @State private var showDonation = false
    @State private var showDeleteAllConfirmation = false
    @State private var isErasing = false
    @State private var eraseResult: EraseResult?
    private var emergencyContact: EmergencyContact { EmergencyContactStore.shared.contact }

    private enum EraseResult {
        case done
        case failed([DataEraser.Failure])

        var title: String {
            switch self {
            case .done: return "Your data is deleted"
            case .failed: return "Some data is still here"
            }
        }

        var message: String {
            switch self {
            case .done:
                return "Commutes, places, drives and downloads are gone from this iPhone. Your settings stayed."
            case .failed(let failures):
                let left = failures.map(\.description).formatted(.list(type: .and))
                return "Steddi couldn't delete \(left). Try again."
            }
        }
    }

    private func dynamicSwitch(_ title: String, _ detail: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
            Text(detail)
        }
    }

    private static var musicFooter: String {
        let phone = "Music gets quieter and podcasts pause while directions are spoken. Once Apple Music is on, its songs show titles, artwork and a play button."
        let car = SpotifyAccount.shared.isOffered
            ? "Spotify shows its songs once connected. Other apps show a plain Now Playing bar, and nothing in CarPlay."
            : "Other apps show a plain Now Playing bar, and nothing in CarPlay."
        return "\(phone) \(car)"
    }

    private static var erasedConnections: String {
        SpotifyAccount.shared.isOffered ? ", emergency contact and Spotify connection" : " and emergency contact"
    }

    private static var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    private var fadingTheme: Binding<String> {
        Binding(
            get: { themeModeEx },
            set: {
                LookFade.start()
                themeModeEx = $0
            }
        )
    }

    private var useMiles: Binding<Bool> {
        Binding(
            get: { units == MeasurementUnit.miles.rawValue },
            set: { units = $0 ? MeasurementUnit.miles.rawValue : MeasurementUnit.kilometers.rawValue }
        )
    }

    var body: some View {
        NavigationStack {
            SteddiList {
                // MARK: - Appearance
                Section {
                    Text("Accent color")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden, edges: .bottom)
                    HStack(spacing: 12) {
                        Spacer()
                        ForEach(SteddiTheme.AccentOption.allCases, id: \.self) { option in
                            let isSelected = accentColor == option.rawValue
                            Button {
                                LookFade.start()
                                accentColor = option.rawValue
                                NotificationCenter.default.post(name: .steddiAccentColorChanged, object: nil)
                            } label: {
                                Circle()
                                    .fill(option.color)
                                    .frame(width: 36, height: 36)
                                    .overlay {
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 14, weight: .bold))
                                                .foregroundStyle(option.contrastingGlyph)
                                        }
                                    }
                                    .overlay {
                                        if isSelected {
                                            Circle()
                                                .stroke(SteddiTheme.textPrimary, lineWidth: 3)
                                                .frame(width: 44, height: 44)
                                        }
                                    }
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.displayName)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Theme")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Picker("Theme", selection: fadingTheme) {
                            ForEach(ThemeModeEx.allCases, id: \.rawValue) { mode in
                                Text(mode.displayName).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .onChange(of: themeModeEx) {
                        ThemeEngine.shared.baseMode = ThemeModeEx(rawValue: themeModeEx) ?? .dynamic
                    }

                    if themeModeEx == ThemeModeEx.dynamic.rawValue {
                        dynamicSwitch(
                            "Follow the sun", "Fades at sunrise and sunset", isOn: $dynamicComponents.solarCycle
                        )
                        dynamicSwitch(
                            "Gray panels in bad weather", "Grayer under clouds, darker in a storm",
                            isOn: $dynamicComponents.weatherResponse
                        )
                        dynamicSwitch(
                            "Warmer colors on hot days", "A slight tint", isOn: $dynamicComponents.temperatureTinting
                        )
                        Toggle("Go dark in tunnels", isOn: $dynamicComponents.tunnelDetection)
                        dynamicSwitch(
                            "Fade through gray", "Only shows with Follow the sun on", isOn: $dynamicComponents.greyMode
                        )
                    }
                } header: {
                    Text("Appearance")
                }
                .onChange(of: dynamicComponents) {
                    ThemeEngine.shared.dynamicComponents = dynamicComponents
                }

                // MARK: - Navigation
                Section {
                    NavigationLink {
                        RoutingDefaultsView()
                    } label: {
                        Label("Routing defaults", systemImage: "arrow.triangle.branch")
                    }

                    Toggle("Voice guidance", isOn: Binding(
                        get: { voiceGuidanceEnabled },
                        set: { VoiceGuidanceService.shared.setInSettings($0) }
                    ))

                    if voiceGuidanceEnabled {
                        VoicePicker()
                    }

                    Picker("Haptic feedback", selection: $hapticLevel) {
                        ForEach(HapticLevel.allCases) { level in
                            Text(level.displayName).tag(level.rawValue)
                        }
                    }
                    .onChange(of: hapticLevel) { HapticService.shared.fire(.turnApproaching) }

                    if hapticLevel == HapticLevel.advanced.rawValue {
                        NavigationLink {
                            AdvancedHapticsView()
                        } label: {
                            Label("Fine-tune haptics", systemImage: "slider.horizontal.3")
                        }
                    }
                } header: {
                    Text("Navigation")
                } footer: {
                    Text("Routing defaults has tolls, highways, no-go zones and when to suggest a new route.")
                }

                // MARK: - Music & Audio
                Section {
                    Toggle("Show what's playing", isOn: $showNowPlayingBar)
                    if showNowPlayingBar, let gap = SongCardService.shared.lastGap {
                        Text(gap.text)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Toggle("Lower music for directions", isOn: $voiceNavDuckingEnabled)
                    Toggle("Lower music for alerts", isOn: $alertDuckingEnabled)
                    if showNowPlayingBar { AppleMusicSettingsRow() }
                    if SpotifyAccount.shared.isOffered { SpotifySettingsRows() }
                } header: {
                    Text("Music & Audio")
                } footer: {
                    Text(Self.musicFooter)
                }

                // MARK: - Display Modes
                Section {
                    Toggle("Passenger mode", isOn: $passengerMode)
                        .disabled(accessibilityMode)
                    Toggle("Accessibility mode", isOn: $accessibilityMode)
                } header: {
                    Text("Display")
                } footer: {
                    Text("Passenger mode makes text and icons larger while you drive. Accessibility mode makes them larger still, raises contrast and leaves road names out of the directions on screen.")
                }

                // MARK: - Commutes
                Section {
                    NavigationLink {
                        CommuteListView(showsDone: false)
                    } label: {
                        Label("Manage commutes", systemImage: "arrow.triangle.swap")
                    }
                    NavigationLink {
                        CommuteAnalyticsView()
                    } label: {
                        Label("Drive history", systemImage: "chart.bar.fill")
                    }
                } header: {
                    Text("Commutes")
                }

                // MARK: - Commute Alerts
                CommuteNotificationsSettingsView()

                // MARK: - Emergency
                Section {
                    NavigationLink {
                        EmergencyContactView()
                            .keepsPageOpen()
                    } label: {
                        LabeledContent("Emergency contact") {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(emergencyContact.phone.isEmpty ? "Not set" : emergencyContact.name ?? emergencyContact.phone)
                                if let detail = emergencyContact.detail { Text(detail).font(.footnote) }
                            }
                        }
                    }
                    EmergencyButton()
                } header: {
                    Text("Emergency")
                } footer: {
                    Text("Call for help, text your location, or find a hospital or repair shop nearby.")
                }

                // MARK: - Units
                Section {
                    Picker("Units", selection: useMiles) {
                        Text("Miles").tag(true)
                        Text("Kilometers").tag(false)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Units")
                }

                // MARK: - Developer
                Section {
                    Toggle("Custom routing engine", isOn: $useCustomRouter)
                } header: {
                    Text("Developer")
                } footer: {
                    Text("Experimental. Plans the routes you build for a commute with Steddi's own router. If it finds no route, Steddi uses Apple Maps.")
                }

                // MARK: - About
                Section {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Self.appVersion)
                            .foregroundStyle(SteddiTheme.textSecondary)
                            .font(SteddiTheme.mono(14))
                    }

                    NavigationLink {
                        ScrollView {
                            DataCreditsView()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(SteddiTheme.pageMargin)
                        }
                        .navigationTitle("Map and Weather Data")
                        .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label("Map and weather data", systemImage: "map")
                    }

                    if let report = CarPlayReport.shared.savedFile {
                        ShareLink(item: report) {
                            Label("Share CarPlay problem report", systemImage: "car")
                        }
                    }

                    Button {
                        showDonation = true
                    } label: {
                        Label("Buy me a coffee", systemImage: "cup.and.saucer.fill")
                    }
                } header: {
                    Text("About")
                }

                // MARK: - Delete Data
                Section {
                    Button(role: .destructive) {
                        showDeleteAllConfirmation = true
                    } label: {
                        HStack {
                            Label(isErasing ? "Deleting…" : "Delete All Data", systemImage: "trash.fill")
                            if isErasing {
                                Spacer()
                                ProgressView()
                            }
                        }
                        .foregroundStyle(SteddiTheme.warmRedText)
                    }
                    .disabled(isErasing || savedDataIsClosed || NavigationStateManager.shared.isNavigating)
                } header: {
                    Text("Delete Data")
                } footer: {
                    Text(savedDataIsClosed
                        ? "Your saved data can't be opened right now, so it can't be deleted."
                        : NavigationStateManager.shared.isNavigating
                        ? "End your drive before deleting your data."
                        : "Removes your commutes, places, routes, trips, drives, no-go zones, reports, downloads\(Self.erasedConnections). Settings such as units and theme stay.")
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .disabled(isErasing)
                }
            }
            .sheet(isPresented: $showDonation) {
                DonationView()
            }
            .confirmationDialog(
                "Delete All Data",
                isPresented: $showDeleteAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete Everything", role: .destructive) {
                    Task { await eraseAllData() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Everything Steddi saved about your driving is deleted from this iPhone. You can't undo this.")
            }
            .alert(
                eraseResult?.title ?? "",
                isPresented: Binding(get: { eraseResult != nil }, set: { if !$0 { eraseResult = nil } }),
                presenting: eraseResult
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { result in
                Text(result.message)
            }
            .interactiveDismissDisabled(isErasing)
            .preferredColorScheme(resolvedColorScheme)
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    private func eraseAllData() async {
        isErasing = true
        // A download still running would write its route back after the erase.
        downloads?.removeDownloads(except: [])
        let failures = await DataEraser.live(context: modelContext).eraseAll()
        isErasing = false
        eraseResult = failures.isEmpty ? .done : .failed(failures)
    }
}

#Preview {
    SettingsView()
        .modelContainer(for: NoGoZone.self, inMemory: true)
}
