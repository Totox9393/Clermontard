import SwiftUI

struct SettingsView: View {
    @AppStorage(PassengerAnnouncementSettings.enabledKey) private var announcementsEnabled = false
    @StateObject private var favorites = FavoritesStore.shared
    @StateObject private var quickPlaces = QuickPlacesStore.shared
    @State private var lines: [T2CLine] = []
    @State private var stations: [NearbyStation] = []
    @State private var hasLoadedCatalog = false
    @State private var editingPlace: QuickPlace?

    var body: some View {
        List {
                Section("Accessibilité") {
                    Toggle(isOn: $announcementsEnabled) {
                        Label("Annonces voyageurs", systemImage: "speaker.wave.2.fill")
                    }
                    .onChange(of: announcementsEnabled) { _, value in if !value { PassengerAnnouncementService.shared.stop() } }
                }
                Section("Raccourcis de l’accueil") {
                    ForEach(quickPlaces.places) { place in
                        Button { editingPlace = place } label: {
                            HStack(spacing: 14) {
                                Image(systemName: place.icon == "plus" ? "mappin.and.ellipse" : place.icon)
                                    .frame(width: 28).foregroundStyle(Color(hex: "C60024"))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(place.title).foregroundStyle(.primary)
                                    Text(place.stationID.flatMap { id in stations.first { $0.id == id }?.name } ?? "À configurer")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section("Lignes favorites") {
                    let items = lines.filter { favorites.lineIDs.contains($0.routeID) }
                    if items.isEmpty { Text("Aucune ligne favorite").foregroundStyle(.secondary) }
                    ForEach(items) { line in
                        HStack {
                            LineBadgeView(line: line, size: 40); Text("Ligne \(line.shortName)"); Spacer()
                            Button { favorites.removeLine(id: line.routeID) } label: { Image(systemName: "star.slash") }.buttonStyle(.borderless)
                        }
                    }
                }
                Section("Arrêts favoris") {
                    let items = stations.filter { favorites.stationIDs.contains($0.id) }
                    if favorites.stationIDs.isEmpty { Text("Aucun arrêt favori").foregroundStyle(.secondary) }
                    ForEach(items) { station in
                        HStack {
                            Label(station.name, systemImage: "mappin"); Spacer()
                            Button { favorites.removeStation(id: station.id) } label: { Image(systemName: "star.slash") }.buttonStyle(.borderless)
                        }
                    }
                    let missing = favorites.stationIDs.subtracting(items.map(\.id))
                    ForEach(missing.sorted(), id: \.self) { id in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(favorites.stationNames[id] ?? "Arrêt favori")
                                Text(hasLoadedCatalog ? "Absent du réseau chargé" : "Réseau non chargé")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { favorites.removeStation(id: id) } label: {
                                Image(systemName: "star.slash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Retirer cet arrêt des favoris")
                        }
                    }
                }
            Section {
                NavigationLink {
                    LegalPageView()
                } label: {
                    Label("À propos de Clermontard", systemImage: "info.circle")
                }
                if let contactURL = LegalPage.contactURL {
                    Link(destination: contactURL) {
                        Label("Contacter le développeur", systemImage: "envelope")
                    }
                }
            }
        }
        .navigationTitle("Paramètres")
        .sheet(item: $editingPlace) { place in
            QuickPlaceEditor(place: place, stations: stations) { quickPlaces.save($0) }
        }
        .task { await loadCatalog() }
        .refreshable { await loadCatalog() }
    }

    private func loadCatalog() async {
        guard let catalog = try? await T2CService.shared.refreshedCatalog(), !Task.isCancelled else { return }
        (lines, stations) = catalog
        favorites.rememberNames(in: stations)
        hasLoadedCatalog = true
    }
}

#Preview { SettingsView() }
