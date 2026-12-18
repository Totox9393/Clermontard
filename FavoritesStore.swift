import Foundation
import Combine

@MainActor final class FavoritesStore: ObservableObject {
    static let shared = FavoritesStore()
    @Published private(set) var lineIDs: Set<String>
    @Published private(set) var stationIDs: Set<String>
    @Published private(set) var stationNames: [String: String]
    private let defaults = UserDefaults.standard
    private init() {
        lineIDs = Set(defaults.stringArray(forKey: "favoriteLineIDs") ?? [])
        stationIDs = Set(defaults.stringArray(forKey: "favoriteStationIDs") ?? [])
        stationNames = defaults.dictionary(forKey: "favoriteStationNames") as? [String: String] ?? [:]
    }
    func isLineFavorite(_ line: T2CLine) -> Bool { lineIDs.contains(line.routeID) }
    func isStationFavorite(_ station: NearbyStation) -> Bool { stationIDs.contains(station.id) }
    func toggle(line: T2CLine) {
        if lineIDs.remove(line.routeID) == nil { lineIDs.insert(line.routeID) }
        defaults.set(lineIDs.sorted(), forKey: "favoriteLineIDs")
    }
    func toggle(station: NearbyStation) {
        if stationIDs.contains(station.id) {
            removeStation(id: station.id)
        } else {
            stationIDs.insert(station.id)
            stationNames[station.id] = station.name
            saveStations()
        }
    }
    func removeLine(id: String) { lineIDs.remove(id); defaults.set(lineIDs.sorted(), forKey: "favoriteLineIDs") }
    func removeStation(id: String) {
        stationIDs.remove(id)
        stationNames.removeValue(forKey: id)
        saveStations()
    }

    func rememberNames(in stations: [NearbyStation]) {
        let knownNames = stations.reduce(into: stationNames) { names, station in
            if stationIDs.contains(station.id) { names[station.id] = station.name }
        }
        guard knownNames != stationNames else { return }
        stationNames = knownNames
        saveStations()
    }

    private func saveStations() {
        defaults.set(stationIDs.sorted(), forKey: "favoriteStationIDs")
        defaults.set(stationNames, forKey: "favoriteStationNames")
    }
}
