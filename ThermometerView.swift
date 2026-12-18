import SwiftUI
import MapKit

private struct StationQueryKey: Equatable {
    let query: String
    let stationCount: Int
}

struct ThermometerView: View {
    @Environment(\.scenePhase) private var scenePhase
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)
    @State private var lines: [T2CLine] = []
    @State private var stations: [NearbyStation] = []
    @State private var alerts: [T2CAlert] = []
    @State private var alertsByLine: [String: [T2CAlert]] = [:]
    @State private var query = ""
    @State private var indexedQuery = ""
    @State private var matchingStations: [NearbyStation] = []
    @State private var loading = true
    @State private var error: String?
    @StateObject private var favorites = FavoritesStore.shared

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sortedLines: [T2CLine] {
        lines.sorted {
            let left = favorites.isLineFavorite($0)
            let right = favorites.isLineFavorite($1)
            return left == right
                ? $0.shortName.localizedStandardCompare($1.shortName) == .orderedAscending
                : left
        }
    }

    private var matchingLines: [T2CLine] {
        guard !indexedQuery.isEmpty else { return [] }
        return sortedLines.filter {
            $0.shortName.localizedStandardContains(indexedQuery) || $0.longName.localizedStandardContains(indexedQuery)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    Label("Horaires, parcours et infos trafic", systemImage: "list.bullet.below.rectangle")
                        .font(.subheadline).foregroundStyle(.secondary)
                    SearchField(placeholder: "Rechercher une ligne ou un arrêt", text: $query)
                    if !searching {
                        Text("Appui long sur une ligne pour l’ajouter aux favoris.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    if loading && lines.isEmpty { ProgressView("Chargement des lignes…") }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("Réessayer") { Task { await load() } }
                    }

                    if searching {
                        if indexedQuery == query.trimmingCharacters(in: .whitespacesAndNewlines) {
                            searchResults
                        } else {
                            ProgressView("Recherche…")
                        }
                    } else {
                        lineGrid
                    }
                }
                .padding(24).frame(maxWidth: 700).frame(maxWidth: .infinity)
            }
            .navigationTitle("Lignes")
            .background(Color(uiColor: .systemBackground))
            .scrollDismissesKeyboard(.interactively)
            .task { if lines.isEmpty { await load() } }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    if let latest = try? await T2CService.shared.getGlobalAlerts() { alerts = latest }
                    do { try await Task.sleep(for: .seconds(60)) } catch { break }
                }
            }
            .task(id: scenePhase == .active ? lines.map(\.routeID) : []) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled && !lines.isEmpty {
                    let routeIDs = lines.map(\.routeID)
                    var updatedAlerts = alertsByLine
                    for start in stride(from: 0, to: routeIDs.count, by: 6) {
                        guard !Task.isCancelled else { return }
                        let batch = Array(routeIDs[start..<min(start + 6, routeIDs.count)])
                        await withTaskGroup(of: (String, [T2CAlert]?).self) { group in
                            for id in batch {
                                group.addTask { (id, try? await T2CService.shared.getAlerts(for: id, maxAge: 300)) }
                            }
                            for await (id, result) in group {
                                if let result { updatedAlerts[id] = result }
                            }
                        }
                    }
                    guard !Task.isCancelled else { return }
                    alertsByLine = updatedAlerts
                    do { try await Task.sleep(for: .seconds(300)) } catch { break }
                }
            }
            .task(id: StationQueryKey(query: query, stationCount: stations.count)) {
                let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let snapshot = stations
                guard !value.isEmpty else {
                    indexedQuery = ""
                    matchingStations = []
                    return
                }
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                let worker = Task.detached(priority: .userInitiated) { () -> [NearbyStation] in
                    var results: [NearbyStation] = []
                    for station in snapshot {
                        guard !Task.isCancelled else { return [] }
                        if StationSearch.matches(station.name, query: value) {
                            results.append(station)
                            if results.count == 30 { break }
                        }
                    }
                    return results
                }
                let results = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                matchingStations = results
                indexedQuery = value
            }
            .refreshable { await load() }
        }
    }

    private let categories = ["Favoris", "Tram et lignes principales", "Essentielles", "Structurantes", "Proximité", "Autres lignes"]

    @ViewBuilder private var lineGrid: some View {
        ForEach(categories, id: \.self) { category in
            let group = sortedLines.filter { categoryFor($0) == category }
            if !group.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    if category == "Favoris" {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Favoris", systemImage: "star.fill").font(.headline)
                            Text("Appui long sur un favori pour le retirer.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(category).font(.headline)
                    }
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(group) { line in
                            lineLink(line)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var searchResults: some View {
        if matchingLines.isEmpty && matchingStations.isEmpty && !loading {
            ContentUnavailableView(
                "Aucun résultat",
                systemImage: "magnifyingglass",
                description: Text("Essayez le nom d’un arrêt ou le numéro d’une ligne.")
            )
        }

        if !matchingStations.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                Text("ARRÊTS TROUVÉS")
                    .font(.caption.weight(.semibold)).tracking(1.4).foregroundStyle(.secondary)
                ForEach(matchingStations) { station in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(station.name).font(.headline)
                        ForEach(station.lines.sorted {
                            $0.shortName.localizedStandardCompare($1.shortName) == .orderedAscending
                        }) { line in
                            NavigationLink {
                                UnifiedLineView(line: line, selectedStation: station)
                            } label: {
                                StopLineSearchResult(line: line, stopName: station.name)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }

        if !matchingLines.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text("LIGNES TROUVÉES")
                    .font(.caption.weight(.semibold)).tracking(1.4).foregroundStyle(.secondary)
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(matchingLines) { line in lineLink(line) }
                }
            }
        }
    }

    private func lineLink(_ line: T2CLine) -> some View {
        NavigationLink {
            UnifiedLineView(line: line)
        } label: {
            VStack(spacing: 8) {
                LineBadgeView(line: line, size: 64)
                    .overlay(alignment: .topTrailing) {
                        let lineAlerts = (alertsByLine[line.routeID] ?? []).filter { TrafficAlertMatcher.isCurrent($0) }
                            + alerts.filter { TrafficAlertMatcher.applies($0, to: line) }
                        if !lineAlerts.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(TrafficAlertMatcher.color(for: lineAlerts))
                                .padding(4)
                                .background(.background, in: Circle())
                                .offset(x: 10, y: -8)
                                .accessibilityLabel("Perturbation en cours")
                        }
                    }
                Image(systemName: "arrow.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color(hex: line.colorHex))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button { favorites.toggle(line: line) } label: {
                Label(
                    favorites.isLineFavorite(line) ? "Retirer des favoris" : "Ajouter aux favoris",
                    systemImage: favorites.isLineFavorite(line) ? "star.slash" : "star"
                )
            }
        }
    }
    private func categoryFor(_ line: T2CLine) -> String {
        if favorites.isLineFavorite(line) { return "Favoris" }
        if ["A", "B", "C"].contains(line.shortName) { return "Tram et lignes principales" }
        if line.shortName.hasPrefix("E") { return "Essentielles" }
        if line.shortName.hasPrefix("S") { return "Structurantes" }
        if line.shortName.hasPrefix("P") { return "Proximité" }
        return "Autres lignes"
    }
    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        do {
            (lines, stations) = try await T2CService.shared.networkCatalog()
        }
        catch { self.error = "Impossible de charger les lignes." }
    }
}

private struct UnifiedLineView: View {
    let line: T2CLine
    let selectedStation: NearbyStation?
    @State private var selection: Section
    private enum Section: Hashable {
        case horaires, parcours
    }

    init(line: T2CLine, selectedStation: NearbyStation? = nil) {
        self.line = line
        self.selectedStation = selectedStation
        _selection = State(initialValue: selectedStation == nil ? .horaires : .parcours)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Informations de la ligne", selection: $selection) {
                Text("Horaires").tag(Section.horaires)
                Text("Parcours & Trafic").tag(Section.parcours)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)

            switch selection {
            case .horaires:
                if let selectedStation {
                    StationLineView(station: selectedStation, line: line)
                } else {
                    LineStopsView(line: line)
                }
            case .parcours:
                LineThermometerView(line: line, highlightedStopName: selectedStation?.name)
            }
        }
        .navigationTitle("Ligne \(line.shortName)")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct StopLineSearchResult: View {
    let line: T2CLine
    let stopName: String

    var body: some View {
        HStack(spacing: 16) {
            VStack(spacing: 0) {
                Rectangle().fill(lineColor.opacity(0.55)).frame(width: 3, height: 15)
                Circle().fill(lineColor).frame(width: 12, height: 12)
                    .overlay { Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 3) }
                Rectangle().fill(lineColor.opacity(0.55)).frame(width: 3, height: 15)
            }
            LineBadgeView(line: line, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(stopName).font(.subheadline.weight(.semibold))
                Text("Desservi par la ligne \(line.shortName)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var lineColor: Color { Color(hex: line.colorHex) }
}

struct LineThermometerView: View {
    @Environment(\.scenePhase) private var scenePhase
    let line: T2CLine
    var highlightedStopName: String? = nil
    @State private var groups: [ThermometerDirection] = []
    @State private var selectedID = ""
    @State private var loading = true
    @State private var error: String?
    @State private var highlightPulse = false
    @State private var hasCenteredInitialHighlight = false
    @State private var mapShapes: [LineMapShape] = []
    @State private var mapStops: [LineMapStop] = []
    @State private var mapLoading = false
    @State private var mapError: String?
    @State private var alerts: [T2CAlert] = []
    @State private var globalAlerts: [T2CAlert] = []
    @State private var trafficUnavailable = false
    @State private var trafficLoading = true
    @State private var selectedStopAlerts: StopAlerts?

    private var lineAlerts: [T2CAlert] {
        var seen = Set<String>()
        return (alerts.filter { TrafficAlertMatcher.isCurrent($0) }
            + globalAlerts.filter { TrafficAlertMatcher.applies($0, to: line) })
            .filter { seen.insert(TrafficAlertMatcher.deduplicationKey($0)).inserted }
    }

    private let planID = "__plan__"
    private var offersPlan: Bool {
        let name = line.shortName.uppercased().replacingOccurrences(of: " ", with: "")
        return ["A", "B", "C", "E1", "E2", "E3", "E4", "E5", "E6", "E7", "C.BEN"].contains(name)
            || ((name.hasPrefix("S") || name.hasPrefix("P"))
                && !name.dropFirst().isEmpty && name.dropFirst().allSatisfy(\.isNumber))
    }

    private var selectedGroup: ThermometerDirection? {
        groups.first { $0.id == selectedID } ?? groups.first
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(spacing: 16) {
                        LineBadgeView(line: line, size: 104)
                        Text("Thermomètre de la ligne")
                            .font(.title2.bold())
                    }.frame(maxWidth: .infinity).padding(.top, 12)

                    if !lineAlerts.isEmpty || trafficUnavailable || trafficLoading {
                        TrafficSummaryView(alerts: lineAlerts, unavailable: trafficUnavailable, loading: trafficLoading)
                    }

                    if loading { ProgressView("Construction du parcours…") }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("Réessayer") { Task { await load(); await centerHighlightedStop(using: proxy) } }
                    }

                    if groups.count > 1 || offersPlan {
                        Picker("Affichage", selection: $selectedID) {
                            ForEach(groups) { group in
                                Text(group.label).tag(group.id)
                            }
                            if offersPlan {
                                Text("Plans").tag(planID)
                            }
                        }.pickerStyle(.segmented)
                    }

                    if selectedID == planID {
                        linePlan
                            .frame(maxWidth: .infinity, minHeight: 500)
                    } else if let group = selectedGroup {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("TERMINUS POSSIBLES")
                                .font(.caption2.weight(.semibold)).tracking(1.4).foregroundStyle(.secondary)
                            Text(group.terminusNames.joined(separator: " · "))
                                .font(.headline)
                        }

                        let stops = displayedStops(group)
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                                let highlighted = highlightedStopName.map {
                                    stop.name.localizedStandardContains($0)
                                } ?? false
                                ThermometerStopRow(
                                    stop: stop,
                                    color: Color(hex: line.colorHex),
                                    drawsLine: index < stops.count - 1,
                                    highlighted: highlighted,
                                    pulsing: highlighted && highlightPulse,
                                    alerts: TrafficAlertMatcher.alerts(for: stop.name, line: line, in: lineAlerts),
                                    onShowAlerts: { stopAlerts in
                                        selectedStopAlerts = StopAlerts(name: stop.name, alerts: stopAlerts)
                                    }
                                )
                                .id(stop.id)
                            }
                        }
                    } else if !loading && error == nil {
                        ContentUnavailableView("Parcours indisponible", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                }
                .padding(24).frame(maxWidth: 640).frame(maxWidth: .infinity)
            }
            .navigationTitle("Ligne \(line.shortName)")
            .navigationBarTitleDisplayMode(.inline)
            .background(Color(uiColor: .systemBackground))
            .task {
                await load()
                await centerHighlightedStop(using: proxy)
                hasCenteredInitialHighlight = true
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    do {
                        alerts = try await T2CService.shared.getAlerts(for: line.routeID)
                        trafficUnavailable = false
                    } catch {
                        trafficUnavailable = true
                    }
                    if let latest = try? await T2CService.shared.getGlobalAlerts() { globalAlerts = latest }
                    trafficLoading = false
                    do { try await Task.sleep(for: .seconds(60)) } catch { break }
                }
            }
            .sheet(item: $selectedStopAlerts) { selection in
                StopAlertsView(selection: selection)
            }
            .onChange(of: selectedID) { _, _ in
                guard hasCenteredInitialHighlight else { return }
                if selectedID == planID {
                    Task { await loadPlanIfNeeded() }
                } else {
                    Task { await centerHighlightedStop(using: proxy) }
                }
            }
        }
    }

    @ViewBuilder private var linePlan: some View {
        if mapLoading {
            VStack(spacing: 14) {
                ProgressView()
                Text("Chargement du tracé officiel T2C…")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else if let mapError {
            ContentUnavailableView {
                Label("Plan indisponible", systemImage: "map")
            } description: {
                Text(mapError)
            } actions: {
                Button("Réessayer") { Task { await loadPlanIfNeeded(force: true) } }
            }
        } else if !mapShapes.isEmpty {
            LineRouteMap(line: line, shapes: mapShapes, stops: mapStops)
                .frame(height: 500)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(alignment: .topLeading) {
                    Label("Tracé officiel GTFS", systemImage: "map.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .padding(12)
                }
        }
    }

    @MainActor private func loadPlanIfNeeded(force: Bool = false) async {
        guard offersPlan, !mapLoading, force || mapShapes.isEmpty else { return }
        mapLoading = true
        mapError = nil
        defer { mapLoading = false }
        do {
            async let loadedShapes = T2CService.shared.getLineShapes(for: line.routeID)
            async let loadedStations = T2CService.shared.getStations()
            let (shapes, stations) = try await (loadedShapes, loadedStations)
            guard !shapes.isEmpty else {
                mapError = "T2C ne fournit actuellement aucun tracé pour cette ligne."
                return
            }
            let routeID = line.routeID
            let plan = await Task.detached(priority: .userInitiated) {
                Self.preparePlan(shapes: shapes, stations: stations, routeID: routeID)
            }.value
            try Task.checkCancellation()
            (mapShapes, mapStops) = plan
        } catch is CancellationError {
            return
        } catch {
            mapError = "Impossible de charger le plan. Vérifiez votre connexion puis réessayez."
        }
    }

    nonisolated private static func preparePlan(
        shapes: [T2CLineShape], stations: [NearbyStation], routeID: String
    ) -> ([LineMapShape], [LineMapStop]) {
        // Index spatial grossier : évite des millions de créations de
        // CLLocation et de calculs de distance sur le thread principal.
        let shapeCells = Set(shapes.lazy.flatMap(\.points).map {
            MapGridCell(latitude: Int($0.latitude * 2_000), longitude: Int($0.longitude * 2_000))
        })
        let mapStops = stations.compactMap { station -> LineMapStop? in
            guard station.lines.contains(where: { $0.routeID == routeID }) else { return nil }
            let coordinates = station.platforms.compactMap { platform -> T2CShapePoint? in
                guard platform.routeIDs.contains(routeID),
                      let latitude = platform.latitude,
                      let longitude = platform.longitude else { return nil }
                return T2CShapePoint(latitude: latitude, longitude: longitude)
            }
            guard !coordinates.isEmpty else { return nil }
            let latitude = coordinates.map(\.latitude).reduce(0, +) / Double(coordinates.count)
            let longitude = coordinates.map(\.longitude).reduce(0, +) / Double(coordinates.count)
            // Les stations du catalogue peuvent appartenir à une variante
            // sans shape publiée. Ne pas les dessiner « dans le vide ».
            let latitudeCell = Int(latitude * 2_000)
            let longitudeCell = Int(longitude * 2_000)
            let touchesShape = (-1...1).contains { latitudeOffset in
                (-1...1).contains { longitudeOffset in
                    shapeCells.contains(MapGridCell(
                        latitude: latitudeCell + latitudeOffset, longitude: longitudeCell + longitudeOffset
                    ))
                }
            }
            guard touchesShape else { return nil }
            return LineMapStop(
                id: station.id,
                name: station.name,
                latitude: latitude,
                longitude: longitude
            )
        }
        let mapShapes = shapes.map { shape in
            LineMapShape(id: shape.id, coordinates: shape.points.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            })
        }
        return (mapShapes, mapStops)
    }

    @MainActor private func centerHighlightedStop(using proxy: ScrollViewProxy) async {
        guard let highlightedStopName,
              let group = selectedGroup,
              let target = displayedStops(group).first(where: {
                  $0.name.localizedStandardContains(highlightedStopName)
              }) else { return }
        // Allow the lazy stack to lay out its rows before scrolling to the target.
        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        withAnimation(.easeInOut(duration: 0.45)) {
            proxy.scrollTo(target.id, anchor: .center)
        }
        try? await Task.sleep(for: .milliseconds(450))
        highlightPulse = false
        withAnimation(.easeInOut(duration: 0.32)) {
            highlightPulse = true
        }
        try? await Task.sleep(for: .milliseconds(320))
        withAnimation(.easeInOut(duration: 0.32)) {
            highlightPulse = false
        }
    }

    private func load() async {
        loading = true; error = nil
        defer { loading = false }
        do {
            let directions = try await T2CService.shared.getDirections(for: line.routeID)
            var variants: [ThermometerVariant] = []
            for direction in directions {
                let stops = try await T2CService.shared.getStops(for: line.routeID, direction: direction)
                if !stops.isEmpty { variants.append(ThermometerVariant(direction: direction, stops: stops)) }
            }
            groups = Dictionary(grouping: variants, by: { $0.direction.directionID })
                .map { id, variants in ThermometerDirection(id: id, variants: variants) }
                .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
            if let highlightedStopName,
               let matchingGroup = groups.first(where: { group in
                   group.variants.contains { variant in
                       variant.stops.contains { $0.name.localizedStandardContains(highlightedStopName) }
                   }
               }) {
                selectedID = matchingGroup.id
            } else {
                selectedID = groups.first?.id ?? ""
            }
        } catch { self.error = "Impossible de construire le parcours de cette ligne." }
    }

    private func displayedStops(_ group: ThermometerDirection) -> [ThermometerStop] {
        let matchingVariants = highlightedStopName.map { searchedName in
            group.variants.filter { variant in
                variant.stops.contains { $0.name.localizedStandardContains(searchedName) }
            }
        } ?? []
        let candidates = matchingVariants.isEmpty ? group.variants : matchingVariants
        guard let variant = candidates.max(by: { $0.stops.count < $1.stops.count }) else { return [] }

        let passengerIndexes = variant.stops.indices.filter { !isTechnicalStop(variant.stops[$0].name) }
        let firstPassengerIndex = passengerIndexes.first
        let lastPassengerIndex = passengerIndexes.last

        return variant.stops.enumerated().map { index, stop in
            let technical = isTechnicalStop(stop.name)
            return ThermometerStop(
                id: "\(index)|\(stop.stopID)",
                name: stop.name,
                position: Double(index),
                isTerminus: !technical && (index == firstPassengerIndex || index == lastPassengerIndex),
                isTechnical: technical
            )
        }
    }

    private func isTechnicalStop(_ name: String) -> Bool {
        let normalizedLine = line.shortName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard normalizedLine == "B" || normalizedLine == "C" else { return false }
        return name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .contains("parking")
    }
}

private struct ThermometerStopRow: View {
    let stop: ThermometerStop
    let color: Color
    let drawsLine: Bool
    let highlighted: Bool
    let pulsing: Bool
    let alerts: [T2CAlert]
    let onShowAlerts: ([T2CAlert]) -> Void
    var body: some View {
        let stopColor = stop.isTechnical ? Color.secondary : color
        HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 0) {
                Circle()
                    .fill(stop.isTerminus ? stopColor : Color(uiColor: .systemBackground))
                    .overlay { Circle().stroke(stopColor, lineWidth: 3) }
                    .frame(width: 15, height: 15)
                if drawsLine { Rectangle().fill(stopColor.opacity(0.55)).frame(width: 3, height: 42) }
            }.frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(stop.name)
                    .font(stop.isTerminus ? .body.bold() : .body)
                    .foregroundStyle(stop.isTechnical ? .secondary : .primary)
                if stop.isTerminus { Text("Terminus").font(.caption).foregroundStyle(.secondary) }
                if highlighted { Text("Arrêt recherché").font(.caption.weight(.semibold)).foregroundStyle(color) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if highlighted {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(color.opacity(pulsing ? 0.24 : 0.09))
                        .padding(.horizontal, -8)
                        .padding(.vertical, -4)
                }
            }
            .padding(.top, -2)
            if !alerts.isEmpty {
                Button { onShowAlerts(alerts) } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(TrafficAlertMatcher.color(for: alerts))
                        .frame(width: 44, height: 44, alignment: .top)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Informations trafic pour \(stop.name)")
            }
        }
        .animation(.easeInOut(duration: 0.28), value: pulsing)
        .frame(minHeight: 57, alignment: .top)
    }
}

private enum TrafficAlertMatcher {
    static func applies(_ alert: T2CAlert, to line: T2CLine, now: Date = .now) -> Bool {
        guard isCurrent(alert, now: now) else { return false }
        let references = Set([line.routeID, line.shortName, "L\(line.shortName)"].map { normalizedReference($0) })
        return alert.affectedRoutes.contains { references.contains(normalizedReference($0)) }
    }

    static func isCurrent(_ alert: T2CAlert, now: Date = .now) -> Bool {
        let content = normalized("\(alert.title) \(alert.text)")
        guard !content.isEmpty,
              !content.contains("aucune perturbation"),
              !content.contains("aucun message") else { return false }
        if let start = date(alert.startDatetime), start > now { return false }
        if let end = date(alert.endDatetime), end < now { return false }

        return true
    }

    static func alerts(for stopName: String, line: T2CLine, in alerts: [T2CAlert]) -> [T2CAlert] {
        let name = normalized(stopName)
        guard name.count >= 4 else { return [] }
        var seen = Set<String>()
        return alerts.filter { alert in
            guard isCurrent(alert) else { return false }
            let sentences = alert.text.components(separatedBy: CharacterSet(charactersIn: ".!?") )
            let affected = sentences.contains { sentence in
                let text = " " + normalized(sentence) + " "
                let indicators = ["reporte", "non desservi", "pas desservi", "pas desservie", "supprime", "ferme", "deplace"]
                let nonService = text.contains("pas ") && text.contains("desservi")
                return text.contains(" " + name + " ") && (nonService || indicators.contains { text.contains($0) })
            }
            guard affected else { return false }
            return seen.insert(normalized(alert.title + " " + alert.text)).inserted
        }
    }

    static func color(for alerts: [T2CAlert]) -> Color {
        alerts.contains { !isFuture($0) } ? .red : .orange
    }

    // T2C's alert dates can describe publication, so check dates in the notice too.
    private static func isFuture(_ alert: T2CAlert, now: Date = .now) -> Bool {
        let text = normalized(alert.title + " " + alert.text)
        let months = ["janvier", "fevrier", "mars", "avril", "mai", "juin", "juillet", "aout", "septembre", "octobre", "novembre", "decembre"]
        let pattern = #"\b(\d{1,2})\s+(janvier|fevrier|mars|avril|mai|juin|juillet|aout|septembre|octobre|novembre|decembre)(?:\s+(\d{4}))?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let dayRange = Range(match.range(at: 1), in: text),
              let monthRange = Range(match.range(at: 2), in: text),
              let day = Int(text[dayRange]),
              let monthIndex = months.firstIndex(of: String(text[monthRange])) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let year = Range(match.range(at: 3), in: text).flatMap { Int(text[$0]) } ?? calendar.component(.year, from: now)
        guard let date = calendar.date(from: DateComponents(year: year, month: monthIndex + 1, day: day)) else { return false }
        return calendar.startOfDay(for: date) > calendar.startOfDay(for: now)
    }

    static func deduplicationKey(_ alert: T2CAlert) -> String {
        normalized(alert.text.isEmpty ? alert.title : alert.text)
    }

    private static func normalizedReference(_ value: String) -> String {
        value.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func normalized(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR"))
        return folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : " " }
            .joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func date(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let result = formatter.date(from: value) { return result }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

private struct StopAlerts: Identifiable {
    let name: String
    let alerts: [T2CAlert]
    var id: String { name }
}

private struct StopAlertsView: View {
    let selection: StopAlerts
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Cet arrêt est mentionné dans les informations suivantes.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    ForEach(selection.alerts) { alert in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(alert.title).font(.headline)
                            if !alert.text.isEmpty { Text(alert.text).font(.body) }
                        }
                        Divider()
                    }
                }
                .padding(24)
            }
            .navigationTitle(selection.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct ThermometerVariant: Identifiable {
    let direction: T2CDirection
    let stops: [T2CStop]
    var id: String { direction.id }
}
private struct ThermometerDirection: Identifiable {
    let id: String
    let variants: [ThermometerVariant]
    var terminusNames: [String] { Array(Set(variants.map(\.direction.name))).sorted() }
    var label: String { id == "0" ? "Sens 1" : id == "1" ? "Sens 2" : "Parcours" }
}
private struct ThermometerStop: Identifiable {
    let id: String
    let name: String
    let position: Double
    let isTerminus: Bool
    let isTechnical: Bool
}

private nonisolated struct MapGridCell: Hashable {
    let latitude: Int
    let longitude: Int
}

private nonisolated struct LineMapShape: Identifiable, Sendable {
    let id: String
    let coordinates: [CLLocationCoordinate2D]
}

private nonisolated struct LineMapStop: Identifiable, Sendable {
    let id: String
    let name: String
    let latitude: Double
    let longitude: Double
}

private struct LineRouteMap: View {
    let line: T2CLine
    let shapes: [LineMapShape]
    let stops: [LineMapStop]
    @State private var position: MapCameraPosition = .automatic

    var body: some View {
        Map(position: $position) {
            ForEach(shapes) { shape in
                MapPolyline(coordinates: shape.coordinates)
                .stroke(
                    Color(uiColor: UIColor(Color(hex: line.colorHex)).withAlphaComponent(1)).mix(with: .black, by: 0.18),
                    style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
                )
            }

            ForEach(stops) { stop in
                Annotation(stop.name, coordinate: CLLocationCoordinate2D(
                    latitude: stop.latitude,
                    longitude: stop.longitude
                )) {
                    Circle()
                        .fill(Color(uiColor: .systemBackground))
                        .stroke(Color(hex: line.colorHex), lineWidth: 3)
                        .frame(width: 12, height: 12)
                        .accessibilityLabel(stop.name)
                }
            }

            UserAnnotation()
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll, showsTraffic: false))
        .mapControls {
            MapCompass()
            MapScaleView()
            MapUserLocationButton()
        }
    }
}

#Preview { ThermometerView() }
