import SwiftUI
import SwiftData
import MapKit
import CoreLocation

/// Full-screen map-based trip creation — mirrors RoutePlannerView. Tap the
/// map to add stops in order (numbered pins); the bottom card lists the stops
/// with drag reorder, a flow-mode toggle, and route preferences.
struct TripPlannerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(LocationService.self) private var locationService
    @AppStorage("accentColor") private var accentColor = "lavender"
    @AppStorage(ThemeModeEx.defaultsKey) private var themeModeEx: String = ThemeModeEx.dynamic.rawValue

    /// A presented full-screen cover gets its own presentation context and does
    /// not inherit the presenter's `.preferredColorScheme`, so pin the app theme
    /// here too — otherwise the embedded List and segmented Picker render in the
    /// device appearance and mismatch the theme-colored card when the chosen
    /// theme differs from the device.
    private var resolvedColorScheme: ColorScheme? {
        (ThemeModeEx(rawValue: themeModeEx) ?? .dynamic).colorScheme
    }

    @State private var draft = TripDraft()
    @State private var asksToDiscard = false
    @State private var plannerMapView: MKMapView?
    @State private var saveFailed = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isLandscape: Bool { verticalSizeClass == .compact }

    var body: some View {
        let _ = accentColor // force SwiftUI re-render on accent change
        ZStack {
            TripPlannerMap(
                initialCenter: locationService.currentLocation?.coordinate,
                stops: draft.stops.map(\.coordinate),
                onTapMap: { draft.add($0) },
                mapViewRef: $plannerMapView
            )
            .ignoresSafeArea()

            // Zoom buttons — right side
            VStack(spacing: 8) {
                zoomButton("plus") { zoom(factor: 0.5) }
                zoomButton("minus") { zoom(factor: 2) }
            }
            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(.trailing, 16)
            .padding(.top, isLandscape ? 64 : 180)

            bottomCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

            // Pinned on its own, so a card taller than a landscape screen can't push Cancel and Save off it.
            VStack {
                HStack {
                    // Keep the compact capsule visuals but route each control through
                    // the shared `steddiGlass` treatment (SOLID surface fallback
                    // under Reduce Transparency / Increase Contrast so the map can't
                    // bleed through the labels) and expand each hit region to the
                    // 44pt minimum (contentShape so the padded area still takes the
                    // tap) — these float over the tap-to-add-stop map, so a sub-44pt
                    // near-miss would otherwise fall through and drop an unwanted
                    // stop. Matches this view's own 44pt zoom buttons / NoGoZone.
                    Button("Cancel") {
                        if draft.isWorthKeeping { asksToDiscard = true } else { dismiss() }
                    }
                        .font(.body.weight(.medium))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .padding(10)
                        // Theme-aware over-map scrim behind the glass (same shape),
                        // like the NoGoZone editor — in DARK theme the light frost
                        // would otherwise wash the label out over the map. Drawn
                        // before `.steddiGlass`; suppressed when glass is off.
                        .mapGlassScrim(in: Capsule())
                        .steddiGlass(interactive: true, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Capsule())

                    Spacer()

                    Text("New Trip")
                        .font(SteddiTheme.heading(15))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        // Theme-aware over-map scrim behind the glass (same shape) so
                        // the title stays legible over a dark map in DARK theme.
                        .mapGlassScrim(in: Capsule())
                        .steddiGlass(in: Capsule())

                    Spacer()

                    Button("Save") { saveTrip() }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(draft.canSave ? SteddiTheme.accent : SteddiTheme.textMuted)
                        .padding(10)
                        // Theme-aware over-map scrim behind the glass (same shape) so
                        // the Save label stays legible over a dark map in DARK theme.
                        .mapGlassScrim(in: Capsule())
                        .steddiGlass(interactive: true, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Capsule())
                        .disabled(!draft.canSave)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                if !draft.stops.isEmpty, draft.trimmedName.isEmpty {
                    Text("Name the trip to save it.")
                        .font(SteddiTheme.body(13))
                        .foregroundStyle(SteddiTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .mapGlassScrim(in: Capsule())
                        .steddiGlass(in: Capsule())
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, 16)
                }

                Spacer()
            }
        }
        .alert("The trip wasn't saved", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Steddi couldn't save it. Try again.")
        }
        .confirmationDialog("Discard this trip?", isPresented: $asksToDiscard, titleVisibility: .visible) {
            Button("Discard Trip", role: .destructive) { dismiss() }
            Button("Keep Planning", role: .cancel) {}
        } message: {
            Text("You have placed \(draft.stops.count) stops.")
        }
        .task(id: draft.unnamed?.id) {
            guard let stop = draft.unnamed else { return }
            let found = await PlaceLookup.name(at: stop.coordinate)
            if !Task.isCancelled { draft.answer(found, for: stop.id) }
        }
        .preferredColorScheme(resolvedColorScheme)
    }

    private func zoomButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(SteddiTheme.textPrimary)
                .frame(width: 44, height: 44)
                // Floats over the live tap-to-add-stop map — shared glass treatment
                // so it falls back to a SOLID surface under Reduce Transparency /
                // Increase Contrast instead of a translucent fill the cartography
                // bleeds through. The theme-aware over-map scrim (same shape, behind
                // the glass) keeps the glyph legible over a dark map in DARK theme.
                .mapGlassScrim(in: RoundedRectangle(cornerRadius: 12))
                .steddiGlass(interactive: true, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func zoom(factor: Double) {
        guard let mv = plannerMapView else { return }
        var region = mv.region
        region.span.latitudeDelta = min(region.span.latitudeDelta * factor, 180)
        region.span.longitudeDelta = min(region.span.longitudeDelta * factor, 360)
        mv.setRegion(region, animated: true)
    }

    // MARK: - Bottom Card

    /// Top-rounded shape shared by the bottom card's glass surface and its clip.
    private var bottomCardShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: SteddiTheme.radiusLarge, topTrailingRadius: SteddiTheme.radiusLarge)
    }

    private var bottomCard: some View {
        VStack(spacing: 12) {
            TextField("Trip name", text: $draft.name)
                .font(SteddiTheme.body(15))
                .padding(10)
                .background(SteddiTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 10))

            if draft.stops.isEmpty {
                Text("Tap the map to add stops in order")
                    .font(SteddiTheme.body(13))
                    .foregroundStyle(SteddiTheme.textMuted)
            } else {
                stopList
            }

            // Flow mode toggle
            HStack {
                Text("Between stops")
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Spacer()
                Picker("Flow mode", selection: $draft.flowMode) {
                    Text("Continuous").tag(TripFlowMode.continuous)
                    Text("Manual").tag(TripFlowMode.manual)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }

            // Route preferences
            HStack {
                Text("Custom route preferences")
                    .font(SteddiTheme.body(14))
                    .foregroundStyle(SteddiTheme.textPrimary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { draft.hasOwnPreferences }, set: { draft.setOwnPreferences($0) }
                ))
                    .tint(SteddiTheme.accent)
                    .labelsHidden()
            }

            if draft.hasOwnPreferences {
                HStack(spacing: 16) {
                    Toggle(isOn: $draft.avoidsTolls) {
                        Text("Avoid tolls").font(SteddiTheme.body(13))
                    }
                    .tint(SteddiTheme.accent)
                    Toggle(isOn: $draft.avoidsHighways) {
                        Text("Avoid highways").font(SteddiTheme.body(13))
                    }
                    .tint(SteddiTheme.accent)
                }
                .foregroundStyle(SteddiTheme.textSecondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        // Floats over the live map — shared glass treatment so the card falls back
        // to a SOLID surface under Reduce Transparency / Increase Contrast instead
        // of a translucent fill the cartography bleeds through. The theme-aware
        // over-map scrim (same shape, behind the glass) stops the card content from
        // washing out in DARK theme, exactly like the NoGoZone editor / nav HUD.
        .mapGlassScrim(in: bottomCardShape)
        .steddiGlass(in: bottomCardShape)
        .clipShape(bottomCardShape)
        // Lift the card off the map (kept from the prior look). Applied outside the
        // glass so the shadow sits behind the surface, not on top of its content.
        .shadow(color: .black.opacity(0.3), radius: 16, y: -4)
    }

    private static let rowHeight: CGFloat = 48

    /// Draggable, editable stop list — order here is trip order.
    private var stopList: some View {
        List {
            ForEach(Array(draft.stops.enumerated()), id: \.element.id) { index, stop in
                HStack(spacing: 10) {
                    // At the far side from the drag handle, so reaching for one cannot hit the other.
                    Button {
                        draft.remove(stop.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(SteddiTheme.textMuted)
                            .frame(width: 44, height: Self.rowHeight - 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(draft.name(at: index))")

                    // Numbered stop badge — on-fill digit pairs onAccent with the
                    // raw brand hue (accentBrand), the AA-clearing on-fill pairing.
                    // White on the surface-adaptive text-safe accent was a
                    // dark-on-darkened ~3:1 mispairing in the light theme.
                    Text("\(index + 1)")
                        .font(SteddiTheme.mono(12))
                        .foregroundStyle(SteddiTheme.onAccent)
                        .frame(width: 22, height: 22)
                        .background(SteddiTheme.accentBrand, in: Circle())

                    TextField("Stop name", text: Binding(
                        get: { draft.stops.indices.contains(index) ? draft.name(at: index) : "" },
                        set: { draft.type($0, for: stop.id) }
                    ))
                        .font(SteddiTheme.body(14))
                        .foregroundStyle(SteddiTheme.textPrimary)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
            }
            .onMove { source, destination in
                draft.move(from: source, to: destination)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, .constant(.active)) // always show drag handles
        .environment(\.defaultMinListRowHeight, Self.rowHeight)
        .frame(height: CGFloat(min(draft.stops.count, isLandscape ? 2 : 4)) * Self.rowHeight + 8)
    }

    // MARK: - Save

    private func saveTrip() {
        let (trip, stops) = draft.makeTrip()
        modelContext.insert(trip)
        if trip.stops == nil { trip.stops = [] }
        for stop in stops {
            modelContext.insert(stop)
            trip.stops?.append(stop)
        }

        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            saveFailed = true
            return
        }
        dismiss()
    }
}

// MARK: - Trip Planner Map

/// Map for trip planning: tap to add stops, numbered pins mark the order.
struct TripPlannerMap: UIViewRepresentable {
    let initialCenter: CLLocationCoordinate2D?
    let stops: [CLLocationCoordinate2D]
    let onTapMap: (CLLocationCoordinate2D) -> Void
    @Binding var mapViewRef: MKMapView?

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        mapView.overrideUserInterfaceStyle = SteddiTheme.currentThemeMode.mapInterfaceStyle
        mapView.delegate = context.coordinator
        mapView.preferredConfiguration = SteddiTheme.mapConfiguration(traffic: false)
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.showsUserLocation = true

        if let center = initialCenter {
            mapView.setRegion(
                MKCoordinateRegion(center: center, latitudinalMeters: 8000, longitudinalMeters: 8000),
                animated: false
            )
        }

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        mapView.addGestureRecognizer(tap)
        context.coordinator.mapView = mapView

        DispatchQueue.main.async { mapViewRef = mapView }
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.onTapMap = onTapMap

        let stopAnnotations = mapView.annotations.compactMap { $0 as? StopAnnotation }
        mapView.removeAnnotations(stopAnnotations)

        for (index, coord) in stops.enumerated() {
            let annotation = StopAnnotation()
            annotation.coordinate = coord
            annotation.number = index + 1
            mapView.addAnnotation(annotation)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    class StopAnnotation: MKPointAnnotation {
        var number: Int = 0
    }

    class Coordinator: NSObject, MKMapViewDelegate {
        weak var mapView: MKMapView?
        var onTapMap: ((CLLocationCoordinate2D) -> Void)?

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let mapView, gesture.state == .ended else { return }
            let point = gesture.location(in: mapView)
            let coord = mapView.convert(point, toCoordinateFrom: mapView)
            onTapMap?(coord)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let stop = annotation as? StopAnnotation else { return nil }
            let identifier = "TripStopPin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                ?? MKAnnotationView(annotation: stop, reuseIdentifier: identifier)
            view.annotation = stop

            // Numbered circle pin in the accent color
            let size: CGFloat = 26
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
            view.image = renderer.image { ctx in
                let rect = CGRect(x: 0, y: 0, width: size, height: size)
                ctx.cgContext.setFillColor(SteddiTheme.accentUIColor.cgColor)
                ctx.cgContext.fillEllipse(in: rect)

                // Dual contrast-bearing ring instead of a fixed white edge: a fixed
                // white ring lands ~2.4–3.5:1 on the light-pastel accent fill and
                // ~1.1:1 on a light Apple Maps tile, so the pin loses its edge in
                // light themes. Stroke the inner edge in the on-accent tone (the
                // SAME contrasting color as the digit — near-black on these pastels,
                // so it reads on the fill), and add a thin outer hairline in the
                // OPPOSITE endpoint (light on these accents) so the marker still
                // separates from a dark map tile. Both derive from the canonical
                // WCAG on-fill picker, so the pin stays legible for every accent.
                let innerEdge = SteddiTheme.onAccentRGB
                let outerEdge = ContrastRatio.contrastingForeground(on: innerEdge)
                ctx.cgContext.setStrokeColor(outerEdge.uiColor.cgColor)
                ctx.cgContext.setLineWidth(1)
                ctx.cgContext.strokeEllipse(in: rect.insetBy(dx: 0.5, dy: 0.5))
                ctx.cgContext.setStrokeColor(innerEdge.uiColor.cgColor)
                ctx.cgContext.setLineWidth(1.5)
                ctx.cgContext.strokeEllipse(in: rect.insetBy(dx: 1.75, dy: 1.75))

                let text = "\(stop.number)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold),
                    // The pin fills with the (light pastel) brand accent, so a
                    // white digit washes out — use the on-accent contrasting color.
                    .foregroundColor: SteddiTheme.onAccentRGB.uiColor
                ]
                let textSize = text.size(withAttributes: attributes)
                text.draw(
                    at: CGPoint(x: (size - textSize.width) / 2, y: (size - textSize.height) / 2),
                    withAttributes: attributes
                )
            }
            view.centerOffset = .zero
            return view
        }
    }
}
