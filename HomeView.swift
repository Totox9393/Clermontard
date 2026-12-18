import SwiftUI
import CoreLocation
import Combine

private struct StationSearchRequest: Equatable {
    let query: String
    let stations: [NearbyStation]
}

struct HomeView: View {
    @StateObject private var viewModel = HomeViewModel()
    @StateObject private var groqSummaryVM = GlobalGroqSummaryViewModel()
    @StateObject private var quickPlaces = QuickPlacesStore.shared
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var stationSearchResults: [NearbyStation] = []
    @State private var completedStationQuery = ""
    @State private var editingPlace: QuickPlace?
    @State private var choosingOriginFor: QuickPlace?
    @State private var journeyRequest: QuickPlaceJourneyRequest?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if !searchFocused {
                        BrandHeader().padding(.top, 20).padding(.bottom, 16)
                        GlobalGroqSummaryView(viewModel: groqSummaryVM, lines: viewModel.lines)
                    }
                    VStack(alignment: .leading, spacing: 18) {
                        Text("Partir de…")
                            .font(.system(size: 32, weight: .bold)).tracking(-1)
                        HStack(spacing: 12) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Rechercher un arrêt", text: $query)
                                .focused($searchFocused)
                                .autocorrectionDisabled()
                                .submitLabel(.search)
                            if !query.isEmpty {
                                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                    .accessibilityLabel("Effacer la recherche")
                            }
                        }
                        .padding(.vertical, 16).padding(.horizontal, 16)
                        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))

                        if !searchFocused {
                            quickPlacesGrid
                        }

                        if viewModel.isLoading && viewModel.stations.isEmpty {
                            ProgressView("Chargement des arrêts T2C…").padding(.vertical)
                        } else if let error = viewModel.errorMessage {
                            Text(error).font(.subheadline).foregroundStyle(.secondary)
                            Button("Réessayer") { Task { await viewModel.load() } }
                        } else {
                            stationResults
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 24)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemBackground))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Image(systemName: "gearshape.fill")
                    }
                    .accessibilityLabel("Paramètres")
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationDestination(item: $journeyRequest) { request in
                QuickPlaceJourneyView(request: request)
            }
            .sheet(item: $editingPlace) { place in
                QuickPlaceEditor(place: place, stations: viewModel.stations) { quickPlaces.save($0) }
            }
            .sheet(item: $choosingOriginFor) { place in
                if let destination = station(for: place) {
                    QuickPlaceOriginPicker(
                        nearby: quickNearbyStations,
                        stations: viewModel.stations,
                        destination: destination
                    ) { origin in
                        journeyRequest = QuickPlaceJourneyRequest(origin: origin, destination: destination)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .task(id: StationSearchRequest(query: query, stations: viewModel.stations)) {
                let request = StationSearchRequest(query: query, stations: viewModel.stations)
                let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    stationSearchResults = []
                    completedStationQuery = ""
                    return
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                let worker = Task.detached(priority: .userInitiated) { () -> [NearbyStation] in
                    var matches: [NearbyStation] = []
                    for station in request.stations {
                        guard !Task.isCancelled else { return [] }
                        if StationSearch.matches(station.name, query: trimmed) {
                            matches.append(station)
                        }
                    }
                    return matches.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
                let results = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                stationSearchResults = results
                completedStationQuery = request.query
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                viewModel.locate()
                if viewModel.stations.isEmpty {
                    await viewModel.load()
                } else {
                    await viewModel.refreshGlobalAlerts()
                }
                guard !Task.isCancelled else { return }
                await groqSummaryVM.summarize(alerts: viewModel.generalAlerts)
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    await viewModel.refreshNetworkCatalog()
                    guard !Task.isCancelled else { return }
                    await viewModel.refreshGlobalAlerts()
                    guard !Task.isCancelled else { return }
                    await groqSummaryVM.summarize(alerts: viewModel.generalAlerts)
                }
            }
            .onDisappear { viewModel.stopLocating() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { viewModel.stopLocating() }
            }
            .refreshable {
                viewModel.locate()
                await viewModel.load()
                await groqSummaryVM.summarize(alerts: viewModel.generalAlerts)
            }
        }
    }

    private var quickNearbyStations: [NearbyStation] {
        Array(viewModel.stations.compactMap { station -> (NearbyStation, CLLocationDistance)? in
            guard let distance = viewModel.distance(to: station) else { return nil }
            return (station, distance)
        }.sorted { $0.1 < $1.1 }.prefix(5).map(\.0))
    }

    private func station(for place: QuickPlace) -> NearbyStation? {
        guard let stationID = place.stationID else { return nil }
        return viewModel.stations.first { $0.id == stationID }
    }

    private func open(_ place: QuickPlace) {
        guard place.isConfigured, station(for: place) != nil else {
            editingPlace = place
            return
        }
        choosingOriginFor = place
    }

    private var quickPlacesGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
            ForEach(quickPlaces.places) { place in
                Button { open(place) } label: { quickPlaceCard(place) }
                .buttonStyle(.plain)
                .contextMenu {
                    Button { editingPlace = place } label: { Label("Modifier", systemImage: "pencil") }
                    if place.isConfigured {
                        Button(role: .destructive) { quickPlaces.reset(id: place.id) } label: {
                            Label("Supprimer", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func quickPlaceCard(_ place: QuickPlace) -> some View {
        let icon = place.icon == "plus" ? "mappin.and.ellipse" : place.icon
        return VStack(alignment: .leading, spacing: 8) {
            Text(place.title == "Ajouter un lieu" ? "Autre lieu" : place.title)
                .font(.subheadline.weight(.bold))
                .lineLimit(2)
                .minimumScaleFactor(0.72)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            HStack(alignment: .bottom) {
                Image(systemName: icon)
                    .font(.system(size: 34, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .opacity(0.72)
                Spacer(minLength: 4)
            }
        }
        .foregroundStyle(place.isConfigured ? Color.white : Color(hex: "C60024"))
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 118, maxHeight: 118, alignment: .leading)
        .background(
            place.isConfigured
                ? AnyShapeStyle(LinearGradient(colors: [Color(hex: "A90020"), Color(hex: "D20A32")], startPoint: .topLeading, endPoint: .bottomTrailing))
                : AnyShapeStyle(Color(uiColor: .secondarySystemBackground)),
            in: RoundedRectangle(cornerRadius: 17, style: .continuous)
        )
        .overlay {
            if !place.isConfigured {
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .stroke(Color(hex: "C60024").opacity(0.72), style: StrokeStyle(lineWidth: 2, dash: [7, 6]))
            }
        }
        .shadow(color: Color.black.opacity(0.12), radius: 8, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(place.isConfigured ? "Rejoindre \(place.title)" : "Configurer \(place.title)")
    }


    @ViewBuilder private var stationResults: some View {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let results = searching ? (completedStationQuery == query ? stationSearchResults : []) : viewModel.nearest
        VStack(alignment: .leading, spacing: 6) {
            Text(searching ? "\(results.count) arrêt\(results.count == 1 ? "" : "s")" : "ARRÊTS À PROXIMITÉ")
                .font(.caption.weight(.semibold)).tracking(1.5).foregroundStyle(.secondary)
            if !searching {
                if viewModel.locationMessage != "Arrêts à proximité de votre position" {
                    Text(viewModel.locationMessage).font(.footnote).foregroundStyle(.secondary)
                }
                if viewModel.location != nil && results.isEmpty {
                    Text("Aucun arrêt T2C dans un rayon de 5 km. Vérifiez votre position ou recherchez un arrêt.")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 8)
                }
                if viewModel.location != nil {
                    Button("Actualiser ma position") { viewModel.locate() }
                        .font(.subheadline).padding(.vertical, 8)
                }
                if viewModel.location == nil {
                    Button(viewModel.locationDenied ? "Ouvrir les réglages" : "Me localiser") {
                        if viewModel.locationDenied, let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        else { viewModel.locate() }
                    }.font(.subheadline).padding(.vertical, 10)
                }
            }
            if searching && completedStationQuery == query && results.isEmpty {
                Text("Aucun arrêt trouvé. Essayez un autre nom.")
                    .foregroundStyle(.secondary).padding(.vertical, 20)
            }
            LazyVStack(spacing: 0) {
                ForEach(results) { station in
                    NavigationLink {
                        StationDestinationView(station: station)
                    } label: {
                        HStack(spacing: 16) {
                            VStack(spacing: 5) {
                                if station.lines.contains(where: { $0.isTram }) { Image(systemName: "tram.fill") }
                                if station.lines.contains(where: { !$0.isTram }) { Image(systemName: "bus.fill") }
                            }.font(.title3).frame(width: 26).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(station.name).font(.headline).foregroundStyle(.primary)
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 5) {
                                        ForEach(station.lines) { line in LineBadgeView(line: line, size: 30) }
                                    }
                                    Text("\(station.lines.count) lignes").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            if let distance = viewModel.distance(to: station) {
                                Text(distance < 1000 ? "\(Int(distance.rounded())) m" : String(format: "%.1f km", distance / 1000))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }.padding(.vertical, 20).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }
    }
}

// MARK: - Badge ligne

struct LineBadgeView: View {

    let line: T2CLine

    var size: CGFloat = 48

    private var prefix: String? {
        let name = line.shortName.uppercased().replacingOccurrences(of: " ", with: "")
        guard let first = name.first, "ESP".contains(first), name.count > 1 else { return nil }
        return String(first)
    }
    var body: some View {
        HStack(spacing: 0) {
            if let prefix {
                Text(prefix)
                    .font(.system(size: size * 0.32, weight: .heavy, design: .default))
                    .frame(width: size * 0.25, height: size * 0.72)
                    .foregroundStyle(.white).background(.black)
            }
            Text(prefix == nil ? line.shortName : String(line.shortName.replacingOccurrences(of: " ", with: "").dropFirst()))
                .font(.system(size: size * 0.47, weight: .heavy, design: .rounded))
                .minimumScaleFactor(0.4).lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 3)
                .foregroundStyle(Color(hex: line.textColorHex))
                .background(Color(hex: line.colorHex))
        }
        .frame(width: size, height: size * 0.72)
        .clipShape(RoundedRectangle(cornerRadius: 2))
        .accessibilityLabel("Ligne \(line.shortName)")
    }
}

// MARK: - Alert Card

struct AlertCardView: View {

    let alert: T2CAlert

    var body: some View {

        VStack(
            alignment: .leading,
            spacing: 10
        ) {

            HStack(
                alignment: .top,
                spacing: 10
            ) {

                Image(
                    systemName: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.orange)

                VStack(
                    alignment: .leading,
                    spacing: 4
                ) {

                    Text(alert.title)
                        .font(.headline)

                    if let disruptionLevel =
                        alert.disruptionLevel,
                       !disruptionLevel.isEmpty {

                        Text(disruptionLevel)
                            .font(.caption.bold())
                            .foregroundStyle(.orange)
                    }
                }
            }

            if !alert.text.isEmpty {

                Text(alert.text)
                    .font(.subheadline)
            }

            if let updatedAt =
                alert.updatedAt {

                Label(
                    "Mise à jour : \(updatedAt)",
                    systemImage: "clock"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(
            maxWidth: .infinity,
            alignment: .leading
        )
        .background(
            Color(
                uiColor: .secondarySystemGroupedBackground
            )
        )
        .clipShape(
            RoundedRectangle(
                cornerRadius: 16
            )
        )
    }
}

// MARK: - Couleur HEX

extension Color {

    init(hex: String) {

        let cleaned = hex
            .trimmingCharacters(
                in: CharacterSet.alphanumerics.inverted
            )

        var value: UInt64 = 0

        Scanner(
            string: cleaned
        )
        .scanHexInt64(&value)

        let red: Double
        let green: Double
        let blue: Double

        if cleaned.count == 6 {

            red =
                Double(
                    (value >> 16) & 0xFF
                ) / 255

            green =
                Double(
                    (value >> 8) & 0xFF
                ) / 255

            blue =
                Double(
                    value & 0xFF
                ) / 255

        } else {

            red = 0.15
            green = 0.35
            blue = 0.75
        }

        self.init(
            red: red,
            green: green,
            blue: blue
        )
    }
}

#Preview {

    HomeView()
}
import SwiftUI
import CoreLocation

enum QuickPlaceMode: String, Codable {
    case destination
    case timetable
}

struct QuickPlace: Identifiable, Codable, Equatable {
    let id: Int
    var title: String
    var icon: String
    var stationID: String?
    var mode: QuickPlaceMode

    var isConfigured: Bool { stationID != nil }
}

@MainActor
final class QuickPlacesStore: ObservableObject {
    static let shared = QuickPlacesStore()
    @Published private(set) var places: [QuickPlace]

    private let key = "clermontard.quickPlaces.v1"
    private let defaults = [
        QuickPlace(id: 0, title: "Maison", icon: "house.fill", stationID: nil, mode: .destination),
        QuickPlace(id: 1, title: "Lieu de travail", icon: "briefcase.fill", stationID: nil, mode: .destination),
        QuickPlace(id: 2, title: "Autre lieu", icon: "mappin.and.ellipse", stationID: nil, mode: .destination)
    ]

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([QuickPlace].self, from: data),
           decoded.count == 3 {
            places = decoded.map { item in
                guard item.icon == "plus" else { return item }
                var migrated = item
                migrated.icon = "mappin.and.ellipse"
                if migrated.title == "Ajouter un lieu" { migrated.title = "Autre lieu" }
                return migrated
            }
        } else {
            places = defaults
        }
    }

    func save(_ place: QuickPlace) {
        guard let index = places.firstIndex(where: { $0.id == place.id }) else { return }
        places[index] = place
        persist()
    }

    func reset(id: Int) {
        guard let original = defaults.first(where: { $0.id == id }) else { return }
        save(original)
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(places) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

struct QuickPlaceEditor: View {
    let initialPlace: QuickPlace
    let stations: [NearbyStation]
    let onSave: (QuickPlace) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var place: QuickPlace
    @State private var query = ""
    @State private var indexedQuery = ""

    private let icons = ["house.fill", "briefcase.fill", "graduationcap.fill", "heart.fill", "star.fill", "mappin.and.ellipse", "figure.run", "building.2.fill"]

    init(place: QuickPlace, stations: [NearbyStation], onSave: @escaping (QuickPlace) -> Void) {
        initialPlace = place
        self.stations = stations
        self.onSave = onSave
        var normalized = place
        if normalized.icon == "plus" { normalized.icon = "mappin.and.ellipse" }
        _place = State(initialValue: normalized)
    }

    private var results: [NearbyStation] {
        let trimmed = indexedQuery
        guard !trimmed.isEmpty else { return [] }
        return Array(stations.filter { StationSearch.matches($0.name, query: trimmed) }.prefix(30))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Raccourci") {
                    TextField("Nom du lieu", text: $place.title)
                        .autocorrectionDisabled()
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 12) {
                        ForEach(icons, id: \.self) { icon in
                            Button { place.icon = icon } label: {
                                Image(systemName: icon)
                                    .font(.title3)
                                    .frame(maxWidth: .infinity, minHeight: 42)
                                    .foregroundStyle(place.icon == icon ? .white : Color(hex: "C60024"))
                                    .background(place.icon == icon ? Color(hex: "C60024") : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Section {
                    Label("Ce raccourci vous proposera le prochain trajet depuis l’un des cinq arrêts les plus proches.", systemImage: "location.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Section("Arrêt enregistré") {
                    if let stationID = place.stationID,
                       let station = stations.first(where: { $0.id == stationID }) {
                        Label(station.name, systemImage: "mappin.circle.fill")
                    }
                    SearchField(placeholder: "Rechercher un arrêt", text: $query)
                    ForEach(results) { station in
                        Button {
                            place.stationID = station.id
                            query = ""
                        } label: {
                            HStack {
                                Text(station.name).foregroundStyle(.primary)
                                Spacer()
                                if place.stationID == station.id { Image(systemName: "checkmark").foregroundStyle(Color(hex: "C60024")) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(place.isConfigured ? "Modifier le lieu" : "Configurer le lieu")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: query) {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                indexedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") { onSave(place); dismiss() }
                        .disabled(place.stationID == nil || place.title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

struct QuickPlaceOriginPicker: View {
    let nearby: [NearbyStation]
    let stations: [NearbyStation]
    let destination: NearbyStation
    let onSelect: (NearbyStation) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var searchResults: [NearbyStation] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return Array(stations.filter {
            $0.id != destination.id && StationSearch.matches($0.name, query: query)
        }.prefix(30))
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Les 5 arrêts les plus proches") {
                    if nearby.isEmpty { Text("Position indisponible").foregroundStyle(.secondary) }
                    ForEach(nearby.filter { $0.id != destination.id }.prefix(5)) { station in
                        originButton(station)
                    }
                }
                Section("Rechercher un autre départ") {
                    SearchField(placeholder: "Rechercher un arrêt", text: $query)
                    ForEach(searchResults) { station in originButton(station) }
                }
            }
            .navigationTitle("Partir de…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() } } }
        }
    }

    private func originButton(_ station: NearbyStation) -> some View {
        Button { onSelect(station); dismiss() } label: {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(station.name).font(.headline).foregroundStyle(.primary)
                    HStack(spacing: 4) { ForEach(station.lines.prefix(6)) { LineBadgeView(line: $0, size: 25) } }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct QuickPlaceJourneyRequest: Identifiable, Hashable {
    let origin: NearbyStation
    let destination: NearbyStation
    var id: String { "\(origin.id)>\(destination.id)" }
}

struct QuickPlaceJourneyView: View {
    let request: QuickPlaceJourneyRequest
    @State private var journeys: [T2CJourney] = []
    @State private var visibleCount = 1
    @State private var loading = true
    @State private var error: String?

    private var hasDirectJourney: Bool { journeys.contains { $0.legs.count == 1 } }

    private var available: [T2CJourney] {
        journeys.filter { $0.directWalk != nil ? $0.arrivalAt >= .now : $0.departureAt >= .now }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.destination.name).font(.title2.bold())
                    Text("Depuis \(request.origin.name)").foregroundStyle(.secondary)
                }
                if loading { ProgressView("Recherche du prochain itinéraire…") }
                if let error { ContentUnavailableView("Aucun itinéraire", systemImage: "arrow.triangle.branch", description: Text(error)) }
                if hasDirectJourney && !loading {
                    Text("Prochains passages directs")
                        .font(.headline)
                }
                ForEach(Array(available.prefix(visibleCount))) { journey in
                    NavigationLink { JourneyTrackingView(journey: journey) } label: {
                        JourneyCard(journey: journey, recommended: false)
                    }
                    .buttonStyle(.plain)
                }
                if visibleCount < available.count {
                    Button { visibleCount += 1 } label: {
                        Label("Charger un autre itinéraire", systemImage: "chevron.down")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 13)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(24).frame(maxWidth: 700).frame(maxWidth: .infinity)
        }
        .navigationTitle("Itinéraire")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        do {
            let results = try await T2CService.shared.calculateJourneys(
                from: request.origin,
                to: request.destination,
                departureDate: .now,
                limit: 12,
                allowWalking: false,
                preferDirect: true
            )
            let direct = results.filter { $0.legs.count == 1 }
            journeys = direct.isEmpty ? results : direct
            visibleCount = direct.isEmpty ? 1 : min(3, direct.count)
            if journeys.isEmpty { error = "Aucun départ disponible actuellement entre ces deux arrêts." }
        } catch let issue as T2CTimetableIssue {
            self.error = "Itinéraire indisponible. " + issue.message
        } catch {
            self.error = "Le calcul a échoué. Réessayez dans un instant."
        }
    }
}
