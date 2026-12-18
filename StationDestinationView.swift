import SwiftUI

struct StationDestinationView: View {
    let station: NearbyStation

    var body: some View {
        Group {
            if station.lines.count == 1, let line = station.lines.first {
                StationLineView(station: station, line: line)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        Text(station.name)
                            .font(.largeTitle.bold())

                        Text("Quelle ligne prenez-vous ?")
                            .foregroundStyle(.secondary)

                        ForEach(station.lines) { line in
                            NavigationLink {
                                StationLineView(station: station, line: line)
                            } label: {
                                HStack(spacing: 18) {
                                    LineBadgeView(line: line, size: 62)

                                    Text(line.longName.isEmpty ? "Ligne \(line.shortName)" : line.longName)
                                        .font(.headline)
                                        .foregroundStyle(.primary)

                                    Spacer()

                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Divider()
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                }
                .navigationTitle("Choisir une ligne")
            }
        }
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct StationLineView: View {
    let line: T2CLine
    @State private var station: NearbyStation
    @State private var choosingStop = false

    init(station: NearbyStation, line: T2CLine) {
        self.line = line
        _station = State(initialValue: station)
    }
    var body: some View {
        StationPassagesView(station: station, line: line, changeStop: { choosingStop = true })
            .id(station.id)
            .sheet(isPresented: $choosingStop) {
                NavigationStack {
                    LineStopsView(line: line, selectedStationID: station.id) { selected in
                        station = selected
                        choosingStop = false
                    }
                    .navigationTitle("Changer d’arrêt")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fermer") { choosingStop = false } } }
                }.presentationDragIndicator(.visible)
            }
    }
}

private struct StationPassagesView: View {
    let station: NearbyStation
    let line: T2CLine
    let changeStop: () -> Void
    @State private var trafficUnavailable = false
    @ObservedObject private var favorites = FavoritesStore.shared

    @State private var departures: [T2CDeparture] = []
    @State private var messages: [T2CInfoMessage] = []
    @State private var alerts: [T2CAlert] = []
    @State private var directions: [StationDirection] = []
    @State private var loading = true
    @State private var refreshing = false
    @State private var refreshGeneration = UUID()
    @State private var error: String?
    @State private var updatedAt: Date?
    @State private var failedPlatformIDs: Set<String> = []

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(PassengerAnnouncementSettings.enabledKey)
    private var passengerAnnouncementsEnabled = false

    @State private var hasAnnouncedThisVisit = false

    private func minutesString(for date: Date, now: Date) -> String {
        let minutes = Int(ceil(date.timeIntervalSince(now) / 60))
        if minutes <= 0 || minutes > 60 {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return "\(minutes) min"
    }

    private func ageLabel(for departure: T2CDeparture, now: Date) -> String {
        guard let receivedAt = departure.receivedAt else { return "Données non actualisées" }
        let minutes = max(0, Int(now.timeIntervalSince(receivedAt) / 60))
        if minutes == 0 { return "Dernière donnée il y a moins d’une minute" }
        if minutes < 60 { return "Dernière donnée il y a \(minutes) min" }
        return "Dernière donnée à \(receivedAt.formatted(date: .abbreviated, time: .shortened))"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(spacing: 18) {
                    LineBadgeView(line: line, size: 104)
                    Button(action: changeStop) {
                        VStack(spacing: 8) {
                            Text(station.name)
                                .font(.system(size: 28, weight: .bold)).multilineTextAlignment(.center)
                                .foregroundStyle(.primary)
                            Label("Changer d’arrêt", systemImage: "chevron.down")
                                .font(.subheadline.weight(.medium))
                        }.frame(maxWidth: .infinity).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity).padding(.top, 12)
                TrafficSummaryView(alerts: alerts, messages: messages, unavailable: trafficUnavailable, loading: loading)

                HStack {
                    Text("Prochains passages")
                        .font(.title2.bold())

                    if let updatedAt {
                        Text("· \(updatedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Actualisé à \(updatedAt.formatted(date: .omitted, time: .shortened))")
                    }

                    Spacer()

                    if loading {
                        ProgressView()
                    }
                }

                if let error {
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Button("Réessayer") {
                        Task {
                            await refresh()
                        }
                    }
                }

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    passageList(at: context.date)
                }


            }
            .padding(24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemBackground))
        .navigationTitle("Ligne \(line.shortName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                let favorite = favorites.isStationFavorite(station)
                Button {
                    favorites.toggle(station: station)
                } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                }
                .accessibilityLabel(favorite ? "Retirer des arrêts favoris" : "Ajouter aux arrêts favoris")
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else {
                return
            }

            await refresh()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return
                }
                await refresh(allowAnnouncement: !hasAnnouncedThisVisit)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                refreshGeneration = UUID()
                refreshing = false
                loading = false
            }
        }
        .refreshable {
            hasAnnouncedThisVisit = false
            await refresh()
        }
        .onDisappear {
            PassengerAnnouncementService.shared.stop()
        }
    }

    // MARK: - Sections affichées

    private func passageList(at now: Date) -> some View {
        let upcoming = departures.filter { ($0.isCancelled ? $0.scheduledAt ?? $0.dueAt : $0.dueAt) > now }
        let sections = makeDirectionSections(directions: directions, departures: upcoming)
        return VStack(alignment: .leading, spacing: 24) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 16) {
                    Label(section.title, systemImage: "arrow.up.right").font(.title3.bold())
                    if section.departures.isEmpty {
                        if loading {
                            Text("Chargement des passages…").foregroundStyle(.secondary)
                        } else if directions.first(where: { $0.id == section.id }).map({
                            !$0.platformIDs.isDisjoint(with: failedPlatformIDs)
                        }) ?? (error != nil) {
                            Label("Indisponible", systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        } else {
                            Text("Aucun passage annoncé pour cette direction.").foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(section.departures.prefix(6)) { departure in
                            passageRow(departure, at: now)
                        }
                    }
                    Divider()
                }
            }
            if !loading && sections.isEmpty {
                if error == nil {
                    Text("Aucun passage annoncé à cet arrêt pour le moment.").foregroundStyle(.secondary)
                } else {
                    Label("Indisponible", systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
        }
        .font(.subheadline)
    }

    private func passageRow(_ departure: T2CDeparture, at now: Date) -> some View {
        let live = departure.isRealtime && departure.isFresh(at: now)
        let stale = departure.isRealtime && !live
        let color: Color = departure.isCancelled ? .red : stale ? .orange : live ? .green : .primary
        let time = (departure.scheduledAt ?? departure.dueAt).formatted(date: .omitted, time: .shortened)
        let status = departure.isCancelled ? "Annulé"
            : stale ? "Données non actualisées" : live ? "Temps réel" : "Horaire théorique"

        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if live {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .symbolEffect(.pulse, isActive: !reduceMotion)
                            .accessibilityHidden(true)
                    }
                    Text(status)
                }
                .fontWeight(.semibold)
                .foregroundStyle(color)
                if stale {
                    Text(ageLabel(for: departure, now: now))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let info = departure.info, !info.isEmpty {
                    Text(info).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if live, let timing = timingComparison(for: departure) {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(minutesString(for: timing.scheduledAt, now: now))
                            .foregroundStyle(.secondary)
                            .strikethrough()
                        Image(systemName: "arrow.right").font(.caption.weight(.semibold))
                        Text(minutesString(for: timing.estimatedAt, now: now))
                    }
                    .font(.headline)
                    Text(timing.label).font(.caption.weight(.semibold))
                }
                .foregroundStyle(timing.isDelayed ? Color.orange : Color.green)
                .monospacedDigit()
            } else {
                Text(live ? minutesString(for: departure.dueAt, now: now)
                    : stale ? departure.dueAt.formatted(date: .omitted, time: .shortened) : time)
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .strikethrough(departure.isCancelled)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func makeDirectionSections(
        directions sourceDirections: [StationDirection],
        departures sourceDepartures: [T2CDeparture]
    ) -> [PassageSection] {
        var sections = sourceDirections.map {
            PassageSection(
                id: $0.id,
                title: $0.names.first ?? "Direction non précisée",
                departures: []
            )
        }

        for departure in sourceDepartures {
            let destination = departure.destination ?? "Direction non précisée"

            let normalized = destination.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: .current
            )

            let byName = sourceDirections.firstIndex { direction in
                direction.names.contains { name in
                    name.folding(
                        options: [.caseInsensitive, .diacriticInsensitive],
                        locale: .current
                    ) == normalized
                }
            }

            let byPlatform = sourceDirections.firstIndex {
                $0.platformIDs.contains(departure.stopID)
            }

            if let index = byName ?? byPlatform {
                sections[index].departures.append(departure)
            } else if let index = sections.firstIndex(
                where: { $0.id == "destination:" + destination }
            ) {
                sections[index].departures.append(departure)
            } else {
                sections.append(
                    PassageSection(
                        id: "destination:" + destination,
                        title: destination,
                        departures: [departure]
                    )
                )
            }
        }

        for index in sections.indices {
            let announced = Set(
                sections[index].departures.compactMap(\.destination)
            )
            .sorted()

            if !announced.isEmpty {
                sections[index].title = announced.joined(separator: " / ")
            }
        }

        return sections
    }

    // MARK: - Chargement des directions

    @MainActor
    private func loadDirections() async -> [StationDirection] {
        do {
            let loaded = try await T2CService.shared.getDirections(
                for: line.routeID
            )

            var grouped: [String: StationDirection] = [:]
            let stationPlatformIDs = Set(station.platforms.map(\.id))

            for direction in loaded {
                if Task.isCancelled {
                    return []
                }

                let stops = try await T2CService.shared.getStops(
                    for: line.routeID,
                    direction: direction
                )

                let matchingPlatforms = Set(stops.map(\.stopID))
                    .intersection(stationPlatformIDs)

                guard !matchingPlatforms.isEmpty else {
                    continue
                }

                let key = direction.directionID.isEmpty
                    ? direction.name
                    : direction.directionID

                var group = grouped[key] ?? StationDirection(
                    id: key,
                    names: [],
                    platformIDs: []
                )

                if !group.names.contains(direction.name) {
                    group.names.append(direction.name)
                }

                group.platformIDs.formUnion(matchingPlatforms)
                grouped[key] = group
            }

            let finalDirections = grouped.values.sorted {
                $0.id < $1.id
            }

            directions = finalDirections

            return finalDirections

        } catch {
            print(
                "🔊 ClermonTard : impossible de charger les directions de la ligne \(line.shortName) : \(error.localizedDescription)"
            )

            return []
        }
    }

    // MARK: - Annonces voyageurs

    private func announcementItems(
        from sections: [PassageSection]
    ) -> [PassengerAnnouncementItem] {
        sections.compactMap { section in
            let directionName = section.title
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !directionName.isEmpty,
                  directionName != "Direction non précisée"
            else {
                return nil
            }

            let firstRealtime = section.departures
                .filter {
                    $0.isRealtime && !$0.isCancelled
                }
                .sorted {
                    $0.dueAt < $1.dueAt
                }
                .first

            let firstTheoretical = section.departures
                .filter {
                    !$0.isRealtime && !$0.isCancelled
                }
                .sorted {
                    $0.dueAt < $1.dueAt
                }
                .first

            let selectedDeparture = firstRealtime ?? firstTheoretical

            return PassengerAnnouncementItem(
                directionName: selectedDeparture?.destination ?? directionName,
                nextDeparture: selectedDeparture?.dueAt,
                isTheoretical: firstRealtime == nil && firstTheoretical != nil
            )
        }
    }

    private func announcePassengerInformation(
        directions announcementDirections: [StationDirection],
        departures announcementDepartures: [T2CDeparture]
    ) {
        let sections = makeDirectionSections(
            directions: announcementDirections,
            departures: announcementDepartures
        )

        let items = announcementItems(
            from: sections
        )

        guard !items.isEmpty else {
            // Très important : on ne marque PAS l'annonce comme effectuée.
            // Si SwiftUI / le GTFS n'était pas encore prêt, un prochain refresh
            // pourra retenter correctement.
            print(
                "🔊 ClermonTard : aucune direction prête pour l'annonce sur \(station.name) / ligne \(line.shortName)."
            )
            return
        }

        hasAnnouncedThisVisit = true

        print(
            "🔊 ClermonTard : annonce \(station.name) / ligne \(line.shortName) : \(items.map(\.directionName).joined(separator: " | "))"
        )

        PassengerAnnouncementService.shared.announce(items)
    }

    // MARK: - Rafraîchissement

    @MainActor
    private func refresh(allowAnnouncement: Bool = true) async {
        guard scenePhase == .active, !refreshing else { return }
        let generation = UUID()
        refreshGeneration = generation
        refreshing = true
        loading = true
        defer {
            if refreshGeneration == generation {
                refreshing = false
                loading = false
            }
        }

        let stopIDs = station.platforms.map(\.id)
        if departures.isEmpty {
            let cached = await T2CService.shared.cachedDepartures(stopIDs: stopIDs, lineID: line.routeID)
            guard !Task.isCancelled, refreshGeneration == generation else { return }
            departures = cached
        }
        async let traffic = try? T2CService.shared.getAlerts(for: line.routeID)
        async let loadedDirections = directions.isEmpty ? loadDirections() : directions

        // Chaque quai remplace sa propre réponse. Les autres restent visibles pendant la mise à jour.
        let byPlatform = await T2CService.shared.getTimetables(
            stopIDs: stopIDs, line: line, limit: 20,
            onPlatform: { stopID, result in
                guard !Task.isCancelled, refreshGeneration == generation else { return }
                let arriving = result.realtimeDepartures + result.theoreticalDepartures + result.cancelledDepartures
                departures = (departures.filter { $0.stopID != stopID } + arriving)
                    .reduce(into: [String: T2CDeparture]()) { unique, departure in
                        if unique[departure.id]?.isCancelled != true { unique[departure.id] = departure }
                    }.values.sorted { $0.dueAt < $1.dueAt }
                if result.issue == nil { updatedAt = .now }
            }
        )
        guard !Task.isCancelled, refreshGeneration == generation else { return }
        loading = false

        failedPlatformIDs = Set(byPlatform.compactMap { id, result in result.issue == nil ? nil : id })
        messages = byPlatform.values.flatMap(\.messages)
            .reduce(into: [String: T2CInfoMessage]()) { $0[$1.id] = $1 }
            .values.sorted { $0.id < $1.id }

        if let issue = byPlatform.values.compactMap(\.issue).first {
            error = failedPlatformIDs.count < byPlatform.count ? "Horaires partiels. " + issue.message : issue.message
        } else {
            error = nil
        }

        let announcementDirections = await loadedDirections
        guard !Task.isCancelled, refreshGeneration == generation else { return }
        if allowAnnouncement && passengerAnnouncementsEnabled && !hasAnnouncedThisVisit {
            let now = Date()
            announcePassengerInformation(
                directions: announcementDirections,
                departures: departures.filter { $0.dueAt > now && (!$0.isRealtime || $0.isFresh(at: now)) }
            )
        }

        let loadedAlerts = await traffic
        guard !Task.isCancelled, refreshGeneration == generation else { return }
        if let loadedAlerts {
            alerts = loadedAlerts
            trafficUnavailable = false
        } else {
            trafficUnavailable = true
        }
    }

    private func timingComparison(for departure: T2CDeparture) -> PassageTimingComparison? {
        guard !departure.isCancelled,
              let scheduledAt = departure.scheduledAt,
              let estimatedAt = departure.estimatedAt else { return nil }

        let difference = estimatedAt.timeIntervalSince(scheduledAt)
        guard abs(difference) >= 120 else { return nil }
        let minutes = max(Int((abs(difference) / 60).rounded()), 1)
        let delayed = difference > 0
        return PassageTimingComparison(
            scheduledAt: scheduledAt,
            estimatedAt: estimatedAt,
            isDelayed: delayed,
            label: delayed ? "+\(minutes) min de retard" : "\(minutes) min d’avance"
        )
    }
}

private struct StationDirection {
    let id: String
    var names: [String]
    var platformIDs: Set<String>
}

private struct PassageSection: Identifiable {
    let id: String
    var title: String
    var departures: [T2CDeparture]
}

private struct PassageTimingComparison {
    let scheduledAt: Date
    let estimatedAt: Date
    let isDelayed: Bool
    let label: String
}
