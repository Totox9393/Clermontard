//
//  T2CService.swift
//  Clermontard
//

import Foundation
import CoreLocation
import ZIPFoundation

actor T2CService {

    static let shared = T2CService()

    private init() {}

    // MARK: - URLs

    private let datasetURL = URL(
        string: """
        https://www.data.gouv.fr/api/1/datasets/syndicat-mixte-des-transports-en-commun-de-lagglomeration-clermontoise-smtc-ac-reseau-t2c-gtfs-gtfs-rt/
        """
    )!

    private let globalAlertsURL = URL(
        string: "https://api.t2c.fr/siv/alerts/banners"
    )!

    private let timetableURL = URL(
        string: "https://qrcode.t2c.fr/api/timetable"
    )!

    // MARK: - Cache GTFS

    private var gtfsIndex: GTFSIndex?
    private var gtfsRefreshTask: Task<GTFSIndex, Error>?
    private var gtfsReadTask: Task<Void, Never>?
    private var gtfsReadDate: Date?
    private var gtfsIndexDate: Date?
    private var nextGTFSCheck = Date.distantPast
    private var gtfsResourceURL: URL?
    private var shapesGeneration = 0
    private var cachedGTFSValidators: GTFSValidators?
    private var timetableSnapshots: [String: TimetableSnapshot]?
    private var journeyFeed: T2CRealtimeFeed?
    private var journeyFeedCheckedAt = Date.distantPast
    private var journeyFeedRequest: Task<T2CRealtimeFeed?, Never>?
    private var journeyCancellations: Set<JourneyRunKey>?


    private var storageDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "TransitData", directoryHint: .isDirectory)
    }

    private var storedArchive: URL { storageDirectory.appending(path: "network.zip") }
    private var storedCatalog: URL { storageDirectory.appending(path: "network-catalog.json") }

    func networkCatalog() async throws -> (lines: [T2CLine], stations: [NearbyStation]) {
        if let gtfsIndex { return (gtfsIndex.lines, gtfsIndex.stations) }
        if let catalog = readCatalog() {
            cachedGTFSValidators = catalog.validators
            return (catalog.lines, catalog.stations)
        }
        let index = try await getGTFSIndex()
        return (index.lines, index.stations)
    }

    func sourceDates() -> (gtfs: Date?, realtime: Date?) {
        let header = (cachedGTFSValidators ?? readCatalog()?.validators)?.lastModified
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return (header.flatMap { formatter.date(from: $0) }, journeyFeed?.timestamp)
    }

    private func readCatalog() -> GTFSCatalog? {
        guard let date = archiveModificationDate(),
              let data = try? Data(contentsOf: storedCatalog),
              let catalog = try? JSONDecoder().decode(GTFSCatalog.self, from: data),
              catalog.archiveDate == date, !catalog.stations.isEmpty, !catalog.lines.isEmpty else { return nil }
        return catalog
    }

    private func archiveModificationDate() -> Date? {
        try? storedArchive.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private func saveCatalog(_ index: GTFSIndex) {
        guard let date = archiveModificationDate() else { return }
        let catalog = GTFSCatalog(
            archiveDate: date, lines: index.lines, stations: index.stations, validators: cachedGTFSValidators
        )
        do {
            try JSONEncoder().encode(catalog).write(to: storedCatalog, options: .atomic)
        } catch {
            print("Clermontard : catalogue hors ligne non enregistré.")
        }
    }

    private func prepareStorageDirectory() throws {
        var directory = storageDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
    }
    private var alertResponses: [String: (loadedAt: Date, alerts: [T2CAlert])] = [:]
    private var alertRequests: [String: Task<[T2CAlert], Error>] = [:]
    private var timetableRequests: [URL: Task<RawTimetablePayload, Error>] = [:]
    private var timetableResponses: [URL: RawTimetablePayload] = [:]
    private var timetableWriteTask: Task<Void, Never>?

    private var lineShapeCache: [String: [T2CLineShape]] = [:]
    private var journeyDepartureCache: [String: JourneyDepartureCache] = [:]

    // MARK: - Lignes

    func getLines() async throws -> [T2CLine] {

        let gtfs = try await getGTFSIndex()

        return gtfs.lines
    }

    func getStations() async throws -> [NearbyStation] {
        try await getGTFSIndex().stations
    }

    func refreshedCatalog() async throws -> (lines: [T2CLine], stations: [NearbyStation]) {
        let local = try await getGTFSIndex()
        let current = if let gtfsRefreshTask { (try? await gtfsRefreshTask.value) ?? local } else { local }
        return (current.lines, current.stations)
    }

    /// Charge les tracés seulement à l'ouverture du plan. Le travail ZIP/CSV
    /// reste sur l'acteur du service et ne bloque donc pas l'interface.
    func getLineShapes(for routeID: String) async throws -> [T2CLineShape] {
        _ = try await getGTFSIndex()
        if let cached = lineShapeCache[routeID] { return cached }
        let generation = shapesGeneration
        let archiveURL: URL
        if FileManager.default.fileExists(atPath: storedArchive.path) {
            archiveURL = storedArchive
        } else {
            let resourceURL: URL
            if let gtfsResourceURL {
                resourceURL = gtfsResourceURL
            } else {
                resourceURL = try findGTFSURL(in: try await getDatasetMetadata())
            }
            let (temporaryURL, response) = try await URLSession.shared.download(from: resourceURL)
            guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
                throw T2CServiceError.invalidResponse
            }
            archiveURL = temporaryURL
        }
        try Task.checkCancellation()
        let shapes = try await Task.detached(priority: .userInitiated) { [self] in
            let archive = try Archive(url: archiveURL, accessMode: .read)
            let tripsText = try extractText("trips.txt", from: archive)
            let shapesText = try extractText("shapes.txt", from: archive)
            return buildLineShapes(routeID: routeID, tripsText: tripsText, shapesText: shapesText)
        }.value
        try Task.checkCancellation()
        guard generation == shapesGeneration else { return shapes }
        if lineShapeCache.count >= 4 {
            lineShapeCache.removeAll(keepingCapacity: true)
        }
        lineShapeCache[routeID] = shapes
        return shapes
    }

    // MARK: - Calcul d'itinéraires

    func calculateJourneys(
        from origin: NearbyStation,
        to destination: NearbyStation,
        departureDate: Date = .now,
        limit: Int = 15,
        allowWalking: Bool = false,
        preferDirect: Bool = false
    ) async throws -> [T2CJourney] {
        guard origin.id != destination.id else { return [] }
        let gtfs = try await getGTFSIndex()
        let candidates = buildJourneyCandidates(
            from: origin,
            to: destination,
            index: gtfs,
            allowWalking: allowWalking
        )

        var journeys: [T2CJourney] = []
        var timetableIssue: T2CTimetableIssue?
        let requestedDeparture = max(departureDate, .now)
        if allowWalking,
           let metres = walkingDistance(from: origin, to: destination),
           metres <= 1_200 {
            let walk = T2CWalkingSegment(
                origin: origin,
                destination: destination,
                distance: metres,
                duration: max(60, metres / 1.25)
            )
            journeys.append(T2CJourney(
                id: "walk|\(origin.id)|\(destination.id)|\(Int(requestedDeparture.timeIntervalSince1970))",
                legs: [],
                departureAt: requestedDeparture,
                arrivalAt: requestedDeparture.addingTimeInterval(walk.duration),
                directWalk: walk
            ))
        }
        let requestedDays = buildActiveServiceDates(
            calendarText: gtfs.calendarText, calendarDatesText: gtfs.calendarDatesText,
            around: requestedDeparture
        ).mapValues { $0.compactMap(serviceDayStart) }
        let stationsByPlatform = gtfs.stations.reduce(into: [String: NearbyStation]()) { stations, station in
            for platform in station.platforms { stations[platform.id] = station }
        }
        let window = requestedDeparture...requestedDeparture.addingTimeInterval(6 * 3600)
        async let upstream = window.lowerBound.timeIntervalSinceNow <= 6 * 3600 && !candidates.isEmpty
            ? loadJourneyFeed() : nil
        var routeUpdates: [JourneyRunKey: JourneyTripUpdate]?
        var foundDirect = false
        for candidate in candidates {
            try Task.checkCancellation()
            if preferDirect && foundDirect && candidate.count > 1 { break }
            var options: [[JourneyRide]] = []
            for leg in candidate {
                let snapshot = try await journeyDepartures(for: leg, window: window)
                timetableIssue = timetableIssue ?? snapshot.issue
                if routeUpdates == nil {
                    routeUpdates = validatedJourneyUpdates(await upstream, index: gtfs, serviceDays: requestedDays)
                }
                options.append(journeyRides(
                    for: leg, in: gtfs, serviceDays: requestedDays, window: window,
                    stationsByPlatform: stationsByPlatform, snapshot: snapshot, routeUpdates: routeUpdates ?? [:]
                ))
                if options.last?.isEmpty == true { break }
            }
            guard options.count == candidate.count, let firstRides = options.first else { continue }

            let earliestStart = max(requestedDeparture, .now)
            let following = options.dropFirst()
            let nextJourneys = Array(firstRides.lazy.compactMap { first in
                self.connectJourney(first: first, following: following, after: earliestStart)
            }.prefix(5))
            if candidate.count == 1 && !nextJourneys.isEmpty {
                foundDirect = true
            }
            journeys.append(contentsOf: nextJourneys)
        }

        if journeys.isEmpty, requestedDays.isEmpty {
            throw T2CServiceError.noScheduledService
        }
        if journeys.isEmpty, let timetableIssue { throw timetableIssue }

        var unique: [String: T2CJourney] = [:]
        for journey in journeys {
            let signature = journey.legs.map { leg in
                let minute = Int(leg.departureAt.timeIntervalSince1970 / 60)
                return [
                    normalize(leg.line.shortName),
                    normalize(leg.origin.name),
                    normalize(leg.destination.name),
                    normalize(leg.direction),
                    String(minute)
                ].joined(separator: "|")
            }.joined(separator: ">")
            if let existing = unique[signature] {
                if journey.arrivalAt < existing.arrivalAt { unique[signature] = journey }
            } else {
                unique[signature] = journey
            }
        }

        return Array(unique.values)
            .filter { $0.departureAt >= Date().addingTimeInterval(-30) }
            .sorted {
                if $0.departureAt != $1.departureAt { return $0.departureAt < $1.departureAt }
                return $0.arrivalAt < $1.arrivalAt
            }
            .prefix(max(limit, 1))
            .map { $0 }
    }

    private func buildJourneyCandidates(
        from origin: NearbyStation,
        to destination: NearbyStation,
        index: GTFSIndex,
        allowWalking: Bool
    ) -> [[JourneyCandidateLeg]] {
        let stationsByID = Dictionary(uniqueKeysWithValues: index.stations.map { ($0.id, $0) })
        let stationIDByStop = Dictionary(
            index.stations.flatMap { station in station.platforms.map { ($0.id, station.id) } },
            uniquingKeysWith: { first, _ in first }
        )
        let linesByID = Dictionary(uniqueKeysWithValues: index.lines.map { ($0.routeID, $0) })

        var uniquePatterns = Set<JourneyPattern>()
        for trip in index.journeyTrips.values {
            var stationIDs: [String] = []
            for stop in trip.stops {
                guard let stationID = stationIDByStop[stop.stopID], stationID != stationIDs.last else { continue }
                stationIDs.append(stationID)
            }
            if stationIDs.count > 1 {
                uniquePatterns.insert(JourneyPattern(lineID: trip.info.routeID, stationIDs: stationIDs))
            }
        }
        let patterns = uniquePatterns.sorted {
            if $0.lineID != $1.lineID { return $0.lineID < $1.lineID }
            return $0.stationIDs.lexicographicallyPrecedes($1.stationIDs)
        }

        var patternsByStation: [String: [JourneyPattern]] = [:]
        for pattern in patterns {
            for stationID in Set(pattern.stationIDs) {
                patternsByStation[stationID, default: []].append(pattern)
            }
        }

        struct State {
            let stationID: String
            let legs: [JourneyCandidateLeg]
            let stopTotal: Int
        }
        var queue = [State(stationID: origin.id, legs: [], stopTotal: 0)]
        var cursor = 0
        var bestDepth: [String: Int] = [origin.id + "|": 0]
        var results: [State] = []

        while cursor < queue.count, results.count < 60 {
            let state = queue[cursor]
            cursor += 1
            guard state.legs.count < 3 else { continue }
            let previousLineID = state.legs.last?.line.routeID

            var boardingOptions: [(stationID: String, walk: T2CWalkingSegment?)] = [(state.stationID, nil)]
            if allowWalking, let current = stationsByID[state.stationID] {
                var nearby: [(stationID: String, walk: T2CWalkingSegment?)] = []
                for candidate in index.stations where candidate.id != current.id {
                    guard let metres = walkingDistance(from: current, to: candidate), metres <= 900 else { continue }
                    let segment = T2CWalkingSegment(
                        origin: current,
                        destination: candidate,
                        distance: metres,
                        duration: max(60, metres / 1.25)
                    )
                    nearby.append((stationID: candidate.id, walk: segment))
                }
                nearby.sort { ($0.walk?.distance ?? 0) < ($1.walk?.distance ?? 0) }
                boardingOptions.append(contentsOf: nearby.prefix(8))
            }

            for option in boardingOptions {
                guard let fromStation = stationsByID[option.stationID] else { continue }
                for pattern in patternsByStation[option.stationID] ?? [] where pattern.lineID != previousLineID {
                    guard let line = linesByID[pattern.lineID],
                          let start = pattern.stationIDs.firstIndex(of: option.stationID) else { continue }
                    for end in (start + 1)..<pattern.stationIDs.count {
                        let nextID = pattern.stationIDs[end]
                        guard nextID != option.stationID, let toStation = stationsByID[nextID] else { continue }
                        let leg = JourneyCandidateLeg(
                            line: line, origin: fromStation, destination: toStation, walkBefore: option.walk
                        )
                        let next = State(
                            stationID: nextID,
                            legs: state.legs + [leg],
                            stopTotal: state.stopTotal + end - start
                        )
                        if nextID == destination.id {
                            results.append(next)
                            continue
                        }
                        let key = nextID + "|" + line.routeID
                        let depth = next.legs.count
                        if depth <= (bestDepth[key] ?? Int.max) {
                            bestDepth[key] = depth
                            queue.append(next)
                        }
                    }
                }
            }
        }

        var unique: [String: State] = [:]
        for result in results {
            let key = result.legs.map { $0.line.routeID + ":" + $0.origin.id + ">" + $0.destination.id }.joined(separator: "|")
            if unique[key] == nil { unique[key] = result }
        }
        return unique.sorted {
            if $0.value.legs.count != $1.value.legs.count { return $0.value.legs.count < $1.value.legs.count }
            if $0.value.stopTotal != $1.value.stopTotal { return $0.value.stopTotal < $1.value.stopTotal }
            return $0.key < $1.key
        }.prefix(8).map(\.value.legs)
    }

    private func journeyRides(
        for leg: JourneyCandidateLeg,
        in index: GTFSIndex,
        serviceDays: [String: [Date]],
        window: ClosedRange<Date>,
        stationsByPlatform: [String: NearbyStation],
        snapshot: JourneyDepartureCache,
        routeUpdates: [JourneyRunKey: JourneyTripUpdate]
    ) -> [JourneyRide] {
        let destinations = Dictionary(uniqueKeysWithValues: leg.destination.platforms.map { ($0.id, $0) })
        let now = Date()
        var rides: [JourneyRide] = []
        for platform in leg.origin.platforms {
            let key = platform.id + "|" + leg.line.routeID
            let occurrences = (index.boardings[key] ?? []).flatMap { boarding -> [JourneyOccurrence] in
                guard let trip = index.journeyTrips[boarding.tripID] else { return [] }
                return (serviceDays[trip.info.serviceID] ?? []).compactMap { day in
                    let date = day.addingTimeInterval(boarding.departure)
                    // Retain nearby scheduled times so a delayed service can enter the search window.
                    guard date >= window.lowerBound.addingTimeInterval(-2 * 3600),
                          date <= window.upperBound.addingTimeInterval(2 * 3600) else { return nil }
                    return JourneyOccurrence(boarding: boarding, serviceStart: day, departureAt: date)
                }
            }
            var cancelled = Set<JourneyOccurrence>()
            var predictions: [JourneyOccurrence: T2CDeparture] = [:]
            for update in snapshot.departures where update.stopID == platform.id {
                let matches = matchingOccurrences(for: update, in: occurrences, trips: index.journeyTrips)
                if update.isCancelled {
                    cancelled.formUnion(matches)
                } else if update.isRealtime, update.isFresh(at: now), matches.count == 1, let match = matches.first {
                    if predictions[match].map({ $0.dueAt != update.dueAt }) == true {
                        // Conflicting predictions cannot reliably identify this departure.
                        cancelled.insert(match)
                    } else {
                        predictions[match] = update
                    }
                }
            }
            for occurrence in occurrences where !cancelled.contains(occurrence) {
                guard let trip = index.journeyTrips[occurrence.boarding.tripID] else { continue }
                let update = routeUpdates[JourneyRunKey(
                    tripID: occurrence.boarding.tripID, serviceStart: occurrence.serviceStart
                )]
                guard update?.unavailable != true,
                      update?.skippedStops.contains(occurrence.boarding.stopIndex) != true else { continue }
                let prediction = predictions[occurrence]
                let upstreamDeparture = update?.departures[occurrence.boarding.stopIndex]
                let departure = upstreamDeparture ?? prediction?.dueAt ?? occurrence.departureAt
                let realtimeReceivedAt = upstreamDeparture == nil ? prediction?.receivedAt : update?.timestamp
                guard window.contains(departure) else { continue }
                var visitedDestinations = Set<String>()
                for stopIndex in trip.stops.indices.dropFirst(occurrence.boarding.stopIndex + 1) {
                    let stop = trip.stops[stopIndex]
                    guard stop.canAlight, let alighting = destinations[stop.stopID],
                          update?.skippedStops.contains(stopIndex) != true,
                          visitedDestinations.insert(stop.stopID).inserted else { continue }
                    let stops = (occurrence.boarding.stopIndex...stopIndex).filter {
                        update?.skippedStops.contains($0) != true
                    }
                    let stations = stops.reduce(into: [NearbyStation]()) { result, offset in
                        if let station = stationsByPlatform[trip.stops[offset].stopID], result.last?.id != station.id {
                            result.append(station)
                        }
                    }
                    guard stations.first?.id == leg.origin.id, stations.last?.id == leg.destination.id else { continue }
                    let stopCount = stops.count - 1
                    let scheduledDuration = stop.arrival.map { $0 - occurrence.boarding.departure }
                    let duration: TimeInterval
                    let arrivalSource: T2CArrivalSource
                    if let arrival = update?.arrivals[stopIndex], arrival > departure {
                        duration = arrival.timeIntervalSince(departure)
                        arrivalSource = .realtime
                    } else if let scheduledDuration, scheduledDuration > 0 {
                        duration = scheduledDuration
                        arrivalSource = realtimeReceivedAt == nil ? .scheduled : .projected
                    } else {
                        duration = Double(stopCount) * (leg.line.isTram ? 105 : 135)
                        arrivalSource = .estimated
                    }
                    rides.append(JourneyRide(
                        candidate: leg, tripID: occurrence.boarding.tripID,
                        boarding: platform, alighting: alighting, stations: stations,
                        direction: trip.info.headsign, stopCount: stopCount, departureAt: departure,
                        arrivalAt: departure.addingTimeInterval(duration), arrivalSource: arrivalSource,
                        realtimeReceivedAt: realtimeReceivedAt,
                        arrivalRealtimeAt: arrivalSource == .realtime ? update?.timestamp : nil
                    ))
                }
            }
        }
        return rides.sorted {
            if $0.departureAt != $1.departureAt { return $0.departureAt < $1.departureAt }
            return $0.arrivalAt < $1.arrivalAt
        }
    }

    private func loadJourneyFeed() async -> T2CRealtimeFeed? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CLERMONTARD_QA_TIMETABLE"] != nil {
            return nil
        }
        #endif

        if let journeyFeedRequest { return await journeyFeedRequest.value }
        if Date().timeIntervalSince(journeyFeedCheckedAt) < 20 { return journeyFeed }
        let url = URL(string: "https://proxy.transport.data.gouv.fr/resource/t2c-clermont-gtfs-rt-trip-update")
        guard let url else { return nil }
        let loader = Task<T2CRealtimeFeed?, Never> {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try? T2CRealtimeFeed(data: data, now: .now)
        }
        journeyFeedRequest = loader
        let result = await loader.value
        journeyFeed = result
        journeyFeedCheckedAt = .now
        journeyFeedRequest = nil
        return result
    }

    private func validatedJourneyUpdates(
        _ feed: T2CRealtimeFeed?, index: GTFSIndex, serviceDays: [String: [Date]]
    ) -> [JourneyRunKey: JourneyTripUpdate] {
        let now = Date()
        guard let feed, T2CRealtimeFeed.isFresh(feed.timestamp, at: now) else {
            return updatesWithKnownCancellations([:], now: now)
        }
        let formatter = DateFormatter()
        formatter.calendar = parisCalendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = parisCalendar.timeZone
        formatter.dateFormat = "yyyyMMdd"
        let serviceStartsByDate = Dictionary(
            Set(serviceDays.values.flatMap { $0 }).map {
                (formatter.string(from: $0.addingTimeInterval(12 * 3600)), $0)
            }, uniquingKeysWith: { first, _ in first }
        )
        let routeNames = Dictionary(index.lines.map { ($0.routeID, $0.shortName) }, uniquingKeysWith: { first, _ in first })
        var updates: [JourneyRunKey: JourneyTripUpdate] = [:]
        var conflicts = Set<JourneyRunKey>()
        for (tripID, predictions) in feed.trips {
            guard let trip = index.journeyTrips[tripID] else { continue }
            for prediction in predictions {
                guard let date = prediction.startDate, let start = serviceStartsByDate[date],
                      serviceDays[trip.info.serviceID]?.contains(start) == true else { continue }
                if let routeID = prediction.routeID, !routeID.isEmpty,
                   routeID != trip.info.routeID && routeID != routeNames[trip.info.routeID] { continue }
                if let startTime = prediction.startTime, !startTime.isEmpty,
                   gtfsSeconds(startTime) != trip.stops.first?.departure { continue }

                let key = JourneyRunKey(tripID: tripID, serviceStart: start)
                let timestamp = min(prediction.timestamp ?? feed.timestamp, feed.timestamp)
                guard T2CRealtimeFeed.isFresh(timestamp, at: now), !conflicts.contains(key) else { continue }
                var update = JourneyTripUpdate(timestamp: timestamp)
                if prediction.relationship != .scheduled {
                    update.unavailable = true
                } else {
                    validateStopUpdates(prediction.stops, for: trip, serviceStart: start, into: &update)
                }
                if let previous = updates[key] {
                    if previous.unavailable || update.unavailable {
                        update.unavailable = true
                    } else {
                        updates.removeValue(forKey: key)
                        conflicts.insert(key)
                        continue
                    }
                }
                updates[key] = update
            }
        }
        return updatesWithKnownCancellations(updates, now: now)
    }

    private func updatesWithKnownCancellations(
        _ fresh: [JourneyRunKey: JourneyTripUpdate], now: Date
    ) -> [JourneyRunKey: JourneyTripUpdate] {
        let file = storageDirectory.appending(path: "journey-cancellations.json")
        let previous = journeyCancellations ?? (try? JSONDecoder().decode(
            Set<JourneyRunKey>.self, from: Data(contentsOf: file)
        )) ?? []
        let cutoff = now.addingTimeInterval(-36 * 3600)
        var known = previous.filter { $0.serviceStart >= cutoff }
        for (key, update) in fresh {
            if update.unavailable {
                known.insert(key)
            } else {
                known.remove(key)
            }
        }
        journeyCancellations = known
        if known != previous {
            do {
                try prepareStorageDirectory()
                try JSONEncoder().encode(known).write(to: file, options: .atomic)
            } catch {
                print("Clermontard : annulations GTFS-RT non enregistrées.")
            }
        }
        var updates = fresh
        for key in known where updates[key] == nil {
            updates[key] = JourneyTripUpdate(timestamp: now, unavailable: true)
        }
        return updates
    }

    private func validateStopUpdates(
        _ predictions: [T2CRealtimeFeed.Stop], for trip: GTFSTripSchedule,
        serviceStart: Date, into update: inout JourneyTripUpdate
    ) {
        var seen = Set<Int>()
        var coherent = true
        for prediction in predictions {
            let matches = trip.stops.indices.filter { offset in
                let stop = trip.stops[offset]
                if let sequence = prediction.sequence, sequence != stop.sequence { return false }
                if let stopID = prediction.id, stopID != stop.stopID { return false }
                return prediction.sequence != nil || prediction.id != nil
            }
            guard matches.count == 1, let offset = matches.first, seen.insert(offset).inserted else {
                coherent = false
                continue
            }
            if prediction.skipped {
                update.skippedStops.insert(offset)
                continue
            }
            guard prediction.hasSchedule else { continue }
            let stop = trip.stops[offset]
            update.arrivals[offset] = validatedEvent(prediction.arrival, seconds: stop.arrival, serviceStart: serviceStart)
            update.departures[offset] = validatedEvent(prediction.departure, seconds: stop.departure, serviceStart: serviceStart)
        }

        var lastEvent: Date?
        for offset in seen.sorted() {
            let arrival = update.arrivals[offset]
            let departure = update.departures[offset]
            if let firstEvent = arrival ?? departure, let lastEvent, firstEvent <= lastEvent { coherent = false }
            if let arrival, let departure, departure < arrival { coherent = false }
            lastEvent = departure ?? arrival ?? lastEvent
        }
        if !coherent {
            update.arrivals.removeAll()
            update.departures.removeAll()
        }
    }

    private func validatedEvent(
        _ event: T2CRealtimeFeed.Event?, seconds: TimeInterval?, serviceStart: Date
    ) -> Date? {
        guard let seconds else { return nil }
        let scheduled = serviceStart.addingTimeInterval(seconds)
        guard let predicted = event?.predictedTime(scheduled: scheduled),
              abs(predicted.timeIntervalSince(scheduled)) <= 2 * 3600 else { return nil }
        return predicted
    }

    private func matchingOccurrences(
        for update: T2CDeparture, in occurrences: [JourneyOccurrence], trips: [String: GTFSTripSchedule]
    ) -> [JourneyOccurrence] {
        let scheduled = update.scheduledAt
        if let tripID = update.tripID {
            let exact = occurrences.filter {
                $0.boarding.tripID == tripID
                    && abs($0.departureAt.timeIntervalSince(scheduled ?? update.dueAt)) < (scheduled == nil ? 7200 : 60)
            }
            if !exact.isEmpty { return exact }
        }
        guard let date = scheduled ?? (update.isCancelled && update.estimatedAt == nil ? update.dueAt : nil)
        else { return [] }
        let direction = normalize(update.destination ?? "")
        return occurrences.filter {
            guard abs($0.departureAt.timeIntervalSince(date)) < 60 else { return false }
            let headsign = normalize(trips[$0.boarding.tripID]?.info.headsign ?? "")
            return (update.isCancelled && direction.isEmpty) || (!direction.isEmpty && direction == headsign)
        }
    }

    private func connectJourney(
        first: JourneyRide,
        following: ArraySlice<[JourneyRide]>,
        after requestedDeparture: Date
    ) -> T2CJourney? {
        let firstWalk = first.candidate.walkBefore
        let start = first.departureAt.addingTimeInterval(-(firstWalk?.duration ?? 0))
        guard start >= requestedDeparture else { return nil }
        var paths = [JourneyPath(lastRide: first, legs: [first.leg(walk: firstWalk, transferBuffer: nil)])]

        for rides in following {
            var bestByAlightingPlatform: [String: JourneyPath] = [:]
            for path in paths {
                for ride in rides {
                    let transfer = transferWalk(from: path.lastRide, to: ride)
                    let interval = ride.departureAt.timeIntervalSince(path.lastRide.arrivalAt)
                    let buffer = interval - transfer.duration
                    let previousReady = path.lastRide.readyAfterArrival
                    let nextReady = ride.readyAfterArrival
                    guard ride.departureAt >= previousReady.addingTimeInterval(transfer.duration),
                          nextReady < (bestByAlightingPlatform[ride.alighting.id]?.lastRide.readyAfterArrival ?? .distantFuture)
                    else { continue }
                    let leg = ride.leg(walk: transfer.segment, transferBuffer: buffer)
                    bestByAlightingPlatform[ride.alighting.id] = JourneyPath(lastRide: ride, legs: path.legs + [leg])
                }
            }
            paths = Array(bestByAlightingPlatform.values)
            if paths.isEmpty { return nil }
        }

        guard let best = paths.min(by: { $0.lastRide.arrivalAt < $1.lastRide.arrivalAt }) else { return nil }
        return T2CJourney(
            id: best.legs.map(\.id).joined(separator: "|"),
            legs: best.legs, departureAt: start, arrivalAt: best.lastRide.arrivalAt, directWalk: nil
        )
    }

    private func transferWalk(from previous: JourneyRide, to next: JourneyRide) -> (
        duration: TimeInterval, segment: T2CWalkingSegment?
    ) {
        let planned = next.candidate.walkBefore
        var distance = planned?.distance ?? 0
        if let fromLat = previous.alighting.latitude, let fromLon = previous.alighting.longitude,
           let toLat = next.boarding.latitude, let toLon = next.boarding.longitude {
            let from = CLLocation(latitude: fromLat, longitude: fromLon)
            let to = CLLocation(latitude: toLat, longitude: toLon)
            distance = max(distance, from.distance(from: to))
        }
        // Platform coordinates give a lower bound. Keep a separate boarding margin.
        let duration = max(planned?.duration ?? 0, distance)
        guard planned != nil || distance >= 50 else { return (duration, nil) }
        return (duration, T2CWalkingSegment(
            origin: previous.candidate.destination, destination: next.candidate.origin,
            distance: distance, duration: duration
        ))
    }

    private func walkingDistance(from lhs: NearbyStation, to rhs: NearbyStation) -> CLLocationDistance? {
        let left = lhs.platforms.compactMap { platform -> CLLocation? in
            guard let latitude = platform.latitude, let longitude = platform.longitude else { return nil }
            return CLLocation(latitude: latitude, longitude: longitude)
        }
        let right = rhs.platforms.compactMap { platform -> CLLocation? in
            guard let latitude = platform.latitude, let longitude = platform.longitude else { return nil }
            return CLLocation(latitude: latitude, longitude: longitude)
        }
        return left.flatMap { a in right.map { a.distance(from: $0) } }.min()
    }

    private func journeyDepartures(
        for leg: JourneyCandidateLeg, window: ClosedRange<Date>
    ) async throws -> JourneyDepartureCache {
        let cacheKey = leg.origin.id + "|" + leg.line.routeID
        let stopIDs = leg.origin.platforms.filter { $0.routeIDs.contains(leg.line.routeID) }.map(\.id)
        if window.lowerBound.timeIntervalSinceNow > 6 * 3600 {
            loadTimetableSnapshots()
            let cancellations = stopIDs.flatMap {
                timetableSnapshots?[$0 + "|" + leg.line.routeID]?.result.cancelledDepartures ?? []
            }
            return JourneyDepartureCache(loadedAt: .now, departures: cancellations, issue: nil)
        }
        if let cached = journeyDepartureCache[cacheKey], Date().timeIntervalSince(cached.loadedAt) < 20 {
            return cached
        }

        let results = await getTimetables(stopIDs: stopIDs, line: leg.line, limit: 40, allowStale: false)
        try Task.checkCancellation()
        loadTimetableSnapshots()
        let knownCancellations = stopIDs.flatMap {
            timetableSnapshots?[$0 + "|" + leg.line.routeID]?.result.cancelledDepartures ?? []
        }
        let snapshot = JourneyDepartureCache(
            loadedAt: .now,
            departures: results.values.flatMap { $0.realtimeDepartures + $0.cancelledDepartures } + knownCancellations,
            issue: results.values.compactMap(\.issue).first
        )
        journeyDepartureCache[cacheKey] = snapshot
        return snapshot
    }

    // MARK: - Directions

    func getDirections(
        for lineID: String
    ) async throws -> [T2CDirection] {

        let gtfs = try await getGTFSIndex()

        return gtfs.directionsByRoute[lineID] ?? []
    }

    // MARK: - Arrêts

    func getStops(
        for lineID: String,
        direction: T2CDirection
    ) async throws -> [T2CStop] {

        let gtfs = try await getGTFSIndex()

        let key = makeDirectionKey(
            routeID: lineID,
            directionID: direction.directionID,
            directionName: direction.name
        )

        return gtfs.stopsByDirection[key] ?? []
    }

    // MARK: - Alertes globales

    func getGlobalAlerts() async throws -> [T2CAlert] {

        try await fetchAlerts(from: globalAlertsURL, key: "", lifetime: 30)
    }

    // MARK: - Alertes ligne

    func getAlerts(
        for lineID: String, maxAge: TimeInterval = 60
    ) async throws -> [T2CAlert] {

        guard let encodedLineID =
                lineID.addingPercentEncoding(
                    withAllowedCharacters: .urlPathAllowed
                )
        else {
            throw T2CServiceError.invalidURL
        }

        var components = URLComponents(
            string:
                "https://api.t2c.fr/siv/alerts/by-line/\(encodedLineID)"
        )

        components?.queryItems = [
            URLQueryItem(
                name: "type",
                value: "Trafic"
            )
        ]

        guard let url = components?.url else {
            throw T2CServiceError.invalidURL
        }

        return try await fetchAlerts(from: url, key: lineID, lifetime: maxAge)
    }

    private func fetchAlerts(from url: URL, key: String, lifetime: TimeInterval) async throws -> [T2CAlert] {
        try Task.checkCancellation()
        if let cached = alertResponses[key], Date().timeIntervalSince(cached.loadedAt) < lifetime {
            return cached.alerts
        }
        if let pending = alertRequests[key] {
            let alerts = try await pending.value
            try Task.checkCancellation()
            return alerts
        }
        let task = Task {
            let request = URLRequest(url: url, timeoutInterval: 8)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
                throw T2CServiceError.invalidResponse
            }
            return try JSONDecoder().decode([T2CAlert].self, from: data)
        }
        alertRequests[key] = task
        defer { alertRequests[key] = nil }
        let alerts = try await task.value
        alertResponses[key] = (.now, alerts)
        try Task.checkCancellation()
        return alerts
    }

    // MARK: - Horaires

    func cachedDepartures(stopIDs: [String], lineID: String) -> [T2CDeparture] {
        loadTimetableSnapshots()
        let now = Date()
        return stopIDs.flatMap { stopID -> [T2CDeparture] in
            guard let snapshot = timetableSnapshots?[stopID + "|" + lineID],
                  now.timeIntervalSince(snapshot.receivedAt) < 86_400 else { return [] }
            let result = snapshot.result
            let available = (result.realtimeDepartures + result.theoreticalDepartures).filter { candidate in
                !result.cancelledDepartures.contains { sameRun($0, candidate) }
            }
            return (available + result.cancelledDepartures)
                .filter { ($0.isCancelled ? $0.scheduledAt ?? $0.dueAt : $0.dueAt) > now }
                .map { departure in
                    var cached = departure
                    cached.isCached = true
                    return cached
                }
        }.reduce(into: [String: T2CDeparture]()) { unique, departure in
            if unique[departure.id]?.isCancelled != true { unique[departure.id] = departure }
        }.values.sorted { $0.dueAt < $1.dueAt }
    }

    func getTimetables(
        stopIDs: [String], line: T2CLine, limit: Int, allowStale: Bool = true,
        onPlatform: (@MainActor @Sendable (String, T2CTimetableResult) -> Void)? = nil
    ) async -> [String: T2CTimetableResult] {
        #if DEBUG
        let delayedStop = ProcessInfo.processInfo.environment["CLERMONTARD_QA_SLOW_PLATFORM"] == "1"
            && Set(stopIDs).count > 1 ? stopIDs.max() : nil
        #endif
        return await withTaskGroup(of: (String, T2CTimetableResult).self) { group in
            for stopID in Set(stopIDs) {
                group.addTask {
                    do {
                        #if DEBUG
                        if stopID == delayedStop { try await Task.sleep(for: .seconds(8)) }
                        #endif
                        let result = try await self.getTimetable(
                            stopID: stopID, line: line, limit: limit, allowStale: allowStale
                        )
                        return (stopID, result)
                    } catch {
                        let issue = self.timetableIssue(for: error)
                        return (stopID, T2CTimetableResult(
                            realtimeDepartures: [], theoreticalDepartures: [], cancelledDepartures: [],
                            messages: [], issue: issue
                        ))
                    }
                }
            }
            var results: [String: T2CTimetableResult] = [:]
            for await (stopID, result) in group {
                guard !Task.isCancelled else { break }
                results[stopID] = result
                if let onPlatform { await onPlatform(stopID, result) }
            }
            return results
        }
    }

    func getTimetable(
        stopID: String,
        line: T2CLine,
        limit: Int = 10,
        allowStale: Bool = true
    ) async throws -> T2CTimetableResult {
        let key = stopID + "|" + line.routeID
        loadTimetableSnapshots()
        let response: T2CTimetableResult?
        let issue: T2CTimetableIssue?

        do {
            let fetched = try await fetchTimetable(stopID: stopID, line: line, limit: 40)
            response = fetched
            issue = fetched.issue
        } catch {
            try Task.checkCancellation()
            response = nil
            issue = timetableIssue(for: error)
        }

        try Task.checkCancellation()
        let now = Date()
        let snapshot = timetableSnapshots?[key]
        let previous = snapshot.flatMap { now.timeIntervalSince($0.receivedAt) < 86_400 ? $0.result : nil }
        let announcedCancellations = response?.cancelledDepartures ?? []
        let knownCancellations = (previous?.cancelledDepartures ?? []).filter { old in
            max(old.scheduledAt ?? old.dueAt, old.dueAt) >= now.addingTimeInterval(-3600)
                && !announcedCancellations.contains { sameRun($0, old) }
        }
        let cancellations = (announcedCancellations + knownCancellations).sorted { $0.dueAt < $1.dueAt }
        let isAvailable: (T2CDeparture) -> Bool = { departure in
            departure.dueAt > now && !cancellations.contains { self.sameRun($0, departure) }
        }

        if let response {
            let hasOnlyStalePredictions = !response.realtimeDepartures.isEmpty
                && !response.realtimeDepartures.contains { $0.isFresh(at: now) }
                && response.theoreticalDepartures.isEmpty && announcedCancellations.isEmpty
            if !hasOnlyStalePredictions || previous == nil {
                let latest = T2CTimetableResult(
                    realtimeDepartures: response.realtimeDepartures,
                    theoreticalDepartures: response.theoreticalDepartures,
                    cancelledDepartures: cancellations, messages: response.messages
                )
                storeTimetableSnapshot(TimetableSnapshot(receivedAt: now, result: latest), key: key)
            }
        }

        let realtime = response?.realtimeDepartures.filter {
            $0.isFresh(at: now) && isAvailable($0)
        } ?? []
        var theoretical = response?.theoreticalDepartures.filter { departure in
            isAvailable(departure) && !realtime.contains { sameRun($0, departure) }
        } ?? []
        if realtime.isEmpty && theoretical.isEmpty {
            do {
                theoretical = try await scheduledDepartures(stopID: stopID, line: line).filter(isAvailable)
            } catch {
                try Task.checkCancellation()
                if response == nil && previous == nil {
                    throw issue ?? T2CTimetableIssue.serverUnavailable
                }
            }
        }
        if issue != nil && theoretical.isEmpty {
            theoretical = previous?.theoreticalDepartures.filter(isAvailable) ?? []
        }

        let canShowStale = allowStale && realtime.isEmpty
            && (issue == nil || issue == .offline || theoretical.isEmpty)
        let staleSource = issue == nil ? response?.realtimeDepartures : previous?.realtimeDepartures
        let stale: [T2CDeparture] = canShowStale ? (staleSource ?? []).filter {
            !$0.isFresh(at: now) || issue != nil
        }.filter(isAvailable).map { departure in
            var cached = departure
            cached.isCached = true
            return cached
        } : []
        return T2CTimetableResult(
            realtimeDepartures: Array((realtime + stale).prefix(limit)),
            theoreticalDepartures: stale.isEmpty ? Array(theoretical.prefix(limit)) : [],
            cancelledDepartures: Array(cancellations.filter { ($0.scheduledAt ?? $0.dueAt) > now }.prefix(limit)),
            messages: response?.messages ?? previous?.messages ?? [], issue: issue
        )
    }

    private func sameRun(_ lhs: T2CDeparture, _ rhs: T2CDeparture) -> Bool {
        if let left = lhs.tripID, let right = rhs.tripID, left == right {
            return parisCalendar.isDate(lhs.scheduledAt ?? lhs.dueAt, inSameDayAs: rhs.scheduledAt ?? rhs.dueAt)
        }
        guard let leftDate = lhs.scheduledAt ?? (lhs.estimatedAt == nil ? lhs.dueAt : nil),
              let rightDate = rhs.scheduledAt ?? (rhs.estimatedAt == nil ? rhs.dueAt : nil),
              abs(leftDate.timeIntervalSince(rightDate)) < 60 else { return false }
        let left = normalize(lhs.destination ?? "")
        let right = normalize(rhs.destination ?? "")
        return left.isEmpty || right.isEmpty || left == right
    }

    private var timetableSnapshotFile: URL {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CLERMONTARD_QA_TIMETABLE"] != nil {
            return storageDirectory.appending(path: "qa-timetables.json")
        }
        #endif
        return storageDirectory.appending(path: "timetables.json")
    }

    private func loadTimetableSnapshots() {
        guard timetableSnapshots == nil else { return }
        let file = timetableSnapshotFile
        timetableSnapshots = (try? JSONDecoder().decode(
            [String: TimetableSnapshot].self, from: Data(contentsOf: file)
        )) ?? [:]
    }

    private func storeTimetableSnapshot(_ snapshot: TimetableSnapshot, key: String) {
        timetableSnapshots?[key] = snapshot
        guard let timetableSnapshots else { return }
        let oldestAllowed = snapshot.receivedAt.addingTimeInterval(-86_400)
        let retained = Dictionary(uniqueKeysWithValues: timetableSnapshots
            .filter { $0.value.receivedAt >= oldestAllowed }
            .sorted { $0.value.receivedAt > $1.value.receivedAt }
            .prefix(150).map { ($0.key, $0.value) })
        self.timetableSnapshots = retained
        guard timetableWriteTask == nil else { return }
        timetableWriteTask = Task {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            flushTimetableSnapshots()
        }
    }

    func flushPendingTimetableWrites() {
        guard let timetableWriteTask else { return }
        timetableWriteTask.cancel()
        flushTimetableSnapshots()
    }

    private func flushTimetableSnapshots() {
        timetableWriteTask = nil
        guard let timetableSnapshots else { return }
        do {
            try prepareStorageDirectory()
            try JSONEncoder().encode(timetableSnapshots)
                .write(to: timetableSnapshotFile, options: .atomic)
        } catch {
            print("Clermontard : cache horaires non enregistré.")
        }
    }

    nonisolated private func timetableIssue(for error: Error) -> T2CTimetableIssue {
        if let issue = error as? T2CTimetableIssue { return issue }
        if error is DecodingError { return .invalidData }
        if let error = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed].contains(error.code) {
            return .offline
        }
        return .serverUnavailable
    }

    private func scheduledDepartures(stopID: String, line: T2CLine) async throws -> [T2CDeparture] {
        let index = try await getGTFSIndex()
        let now = Date()
        let key = stopID + "|" + line.routeID
        return (index.scheduledDeparturesByStopAndRoute[key] ?? [])
            .filter { $0.dueAt > now && $0.dueAt <= now.addingTimeInterval(6 * 3600) }
            .map {
                T2CDeparture(
                    routeID: line.routeID, routeName: line.shortName, stopID: stopID,
                    destination: passengerDestination($0.destination, for: line), dueAt: $0.dueAt,
                    scheduledAt: $0.dueAt, estimatedAt: nil, status: nil, theoretical: true, info: nil,
                    tripID: $0.tripID
                )
            }
    }

    private func fetchTimetable(
        stopID: String,
        line: T2CLine,
        limit: Int = 10
    ) async throws -> T2CTimetableResult {

        var components = URLComponents(
            url: timetableURL,
            resolvingAgainstBaseURL: false
        )

        components?.queryItems = [
            URLQueryItem(
                name: "_stop_code",
                value: stopID
            ),
            URLQueryItem(
                name: "_limit",
                value: String(max(limit * 5, 40))
            )
        ]

        guard let url = components?.url else {
            throw T2CServiceError.invalidURL
        }

        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        let payload = try await rawTimetable(for: request, url: url, stopID: stopID, line: line)
        let rawResponse = payload.response
        guard let rawDepartures = rawResponse.timetable?.timetable else {
            throw T2CTimetableIssue.invalidData
        }
        let dataDate = payload.dataDate
        var invalidDates = false

        let referencedLineIDs = Set(
            (rawResponse.referentialLine ?? [])
                .filter { normalize($0.shortName) == normalize(line.shortName) }
                .map { normalize($0.lineID) }
        )

        var realtime: [T2CDeparture] = []
        var theoretical: [T2CDeparture] = []
        var cancelled: [T2CDeparture] = []

        for raw in rawDepartures {

            guard matchesLine(raw.lineID, line: line)
                    || raw.lineID.map({ referencedLineIDs.contains(normalize($0)) }) == true else {
                continue
            }

            let scheduledDate =
                parseT2CDate(raw.datetime)

            let estimatedDate =
                parseT2CDate(
                    raw.datetimeEstimated
                )

            guard let dueDate =
                    estimatedDate ?? scheduledDate
            else {
                invalidDates = true
                continue
            }

            let departure = T2CDeparture(
                routeID: raw.lineID,
                routeName: line.shortName,
                stopID: stopID,
                destination: passengerDestination(raw.destination, for: line),
                dueAt: dueDate,
                scheduledAt: scheduledDate,
                estimatedAt: estimatedDate,
                status: raw.departureStatus,
                theoretical: raw.theoretical,
                info: cleanHTML(raw.info ?? ""),
                receivedAt: dataDate,
                tripID: raw.tripID
            )

            if departure.isCancelled {

                cancelled.append(
                    departure
                )

            } else if departure.isRealtime {

                realtime.append(
                    departure
                )

            } else {

                theoretical.append(
                    departure
                )
            }
        }

        if invalidDates && realtime.isEmpty && theoretical.isEmpty && cancelled.isEmpty {
            throw T2CTimetableIssue.invalidData
        }

        realtime.sort {
            $0.dueAt < $1.dueAt
        }

        theoretical.sort {
            $0.dueAt < $1.dueAt
        }

        cancelled.sort {
            $0.dueAt < $1.dueAt
        }

        let messages = (rawResponse.message ?? [])
            .compactMap { raw -> T2CInfoMessage? in

                guard
                    let title = raw.title,
                    let content = raw.content
                else {
                    return nil
                }

                let lineRefs =
                    raw.lineRefs ?? []

                if !lineRefs.isEmpty {

                    let applies =
                        lineRefs.contains(
                            line.routeID
                        )
                        || lineRefs.contains(
                            line.shortName
                        )

                    if !applies {
                        return nil
                    }
                }

                return T2CInfoMessage(
                    messageID: raw.id ?? "",
                    title: title,
                    content: cleanHTML(content),
                    validFrom: raw.validStartTime,
                    validUntil: raw.validUntilTime,
                    lineRefs: lineRefs,
                    stopRefs: raw.stopRefs ?? []
                )
            }

        return T2CTimetableResult(
            realtimeDepartures:
                Array(realtime.prefix(limit)),
            theoreticalDepartures:
                Array(theoretical.prefix(limit)),
            cancelledDepartures:
                Array(cancelled.prefix(limit)),
            messages: messages,
            issue: invalidDates ? .invalidData : nil
        )
    }

    private func rawTimetable(
        for request: URLRequest, url: URL, stopID: String, line: T2CLine
    ) async throws -> RawTimetablePayload {
        try Task.checkCancellation()
        #if DEBUG
        if ProcessInfo.processInfo.environment["CLERMONTARD_QA_TIMETABLE"] != nil {
            return try await loadRawTimetable(request, stopID: stopID, line: line)
        }
        #endif

        if let payload = timetableResponses[url], Date().timeIntervalSince(payload.loadedAt) < 10 {
            return payload
        }
        if let pending = timetableRequests[url] { return try await pending.value }

        let task = Task { try await loadRawTimetable(request, stopID: stopID, line: line) }
        timetableRequests[url] = task
        defer { timetableRequests[url] = nil }
        let payload = try await task.value
        timetableResponses = timetableResponses.filter { payload.loadedAt.timeIntervalSince($0.value.loadedAt) < 10 }
        timetableResponses[url] = payload
        try Task.checkCancellation()
        return payload
    }

    private func loadRawTimetable(
        _ request: URLRequest, stopID: String, line: T2CLine
    ) async throws -> RawTimetablePayload {
        let (data, response) = try await timetableResponse(for: request, stopID: stopID, line: line)
        guard let http = response as? HTTPURLResponse, 200..<300 ~= http.statusCode else {
            throw T2CTimetableIssue.serverUnavailable
        }
        let decoded = try JSONDecoder().decode(RawTimetableResponse.self, from: data)
        guard decoded.timetable?.timetable != nil else { throw T2CTimetableIssue.invalidData }
        let loadedAt = Date()
        let age = http.value(forHTTPHeaderField: "Age").flatMap(Int.init) ?? 0
        return RawTimetablePayload(
            response: decoded, loadedAt: loadedAt,
            dataDate: loadedAt.addingTimeInterval(-TimeInterval(min(max(0, age), 86_400)))
        )
    }

    private func timetableResponse(
        for request: URLRequest, stopID: String, line: T2CLine
    ) async throws -> (Data, URLResponse) {
        #if DEBUG
        // Device Hub passes the scenario at launch. Fixtures use a separate timetable cache.
        if let scenario = ProcessInfo.processInfo.environment["CLERMONTARD_QA_TIMETABLE"],
           let url = request.url {
            if scenario == "offline" { throw URLError(.notConnectedToInternet) }
            if scenario == "timeout" { throw URLError(.timedOut) }

            let status = scenario == "503" ? 503 : 200
            let headers = scenario == "stale" ? ["Age": "480"] : [:]
            guard let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
            else { throw T2CServiceError.invalidResponse }

            if scenario == "invalid" { return (Data("<html>Erreur</html>".utf8), http) }
            var passages: [[String: Any]] = []
            if ["live", "stale", "theoretical", "cancelled"].contains(scenario) {
                let scheduled = try await scheduledDepartures(stopID: stopID, line: line).first
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "fr_FR")
                formatter.timeZone = parisCalendar.timeZone
                formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
                let now = Date()
                let dueAt = scenario == "cancelled"
                    ? (scheduled?.dueAt ?? now.addingTimeInterval(600))
                    : now.addingTimeInterval(600)
                var passage: [String: Any] = [
                    "datetime": formatter.string(from: dueAt), "line_id": line.shortName,
                    "destination": scheduled?.destination ?? line.shortName,
                    "theorique": scenario == "theoretical"
                ]
                if scenario == "live" || scenario == "stale" {
                    passage["datetime_estimated"] = formatter.string(from: dueAt.addingTimeInterval(60))
                } else if scenario == "cancelled" {
                    passage["departure_status"] = "cancelled"
                    if let tripID = scheduled?.tripID { passage["trip_id"] = tripID }
                }
                passages = [passage]
            }
            let body = try JSONSerialization.data(withJSONObject: ["timetable": ["timetable": passages]])
            return (body, http)
        }
        #endif
        return try await URLSession.shared.data(for: request)
    }

    // MARK: - GTFS

    private func getGTFSIndex() async throws -> GTFSIndex {
        let now = Date()
        startReadingStoredGTFSIfNeeded(at: now)
        await gtfsReadTask?.value

        if let gtfsIndex {
            if gtfsRefreshTask == nil, now >= nextGTFSCheck {
                startGTFSRefresh()
            }
            return gtfsIndex
        }

        if gtfsRefreshTask == nil { startGTFSRefresh() }
        guard let gtfsRefreshTask else { throw T2CServiceError.invalidGTFS }
        return try await gtfsRefreshTask.value
    }

    private func startReadingStoredGTFSIfNeeded(at date: Date) {
        guard gtfsReadTask == nil, gtfsRefreshTask == nil,
              gtfsIndexDate.map({ !parisCalendar.isDate($0, inSameDayAs: date) }) ?? true,
              gtfsReadDate.map({ !parisCalendar.isDate($0, inSameDayAs: date) }) ?? true,
              FileManager.default.fileExists(atPath: storedArchive.path) else { return }
        gtfsReadDate = date
        gtfsReadTask = Task {
            defer { gtfsReadTask = nil }
            let archive = storedArchive
            guard let index = try? await Task.detached(priority: .utility, operation: {
                try self.buildGTFSIndex(archiveURL: archive)
            }).value else { return }

            let catalog = readCatalog()
            if let catalog { cachedGTFSValidators = catalog.validators }
            applyGTFSIndex(index)
            if catalog == nil { saveCatalog(index) }
        }
    }

    private func startGTFSRefresh() {
        gtfsRefreshTask = Task {
            defer { gtfsRefreshTask = nil }
            do {
                let index = try await refreshGTFS()
                nextGTFSCheck = Date().addingTimeInterval(3600)
                return index
            } catch {
                nextGTFSCheck = Date().addingTimeInterval(300)
                throw error
            }
        }
    }

    private func refreshGTFS() async throws -> GTFSIndex {
        #if DEBUG
        if let scenario = ProcessInfo.processInfo.environment["CLERMONTARD_QA_GTFS"] {
            switch scenario {
            case "offline":
                throw URLError(.notConnectedToInternet)
            case "invalid":
                let invalidArchive = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                try Data("Archive GTFS illisible".utf8).write(to: invalidArchive)
                defer { try? FileManager.default.removeItem(at: invalidArchive) }
                return try buildGTFSIndex(archiveURL: invalidArchive)
            case "removed":
                if let gtfsIndex {
                    let updated = GTFSIndex(
                        stations: gtfsIndex.stations.filter { normalize($0.name) != "jaude" },
                        lines: gtfsIndex.lines, directionsByRoute: gtfsIndex.directionsByRoute,
                        stopsByDirection: gtfsIndex.stopsByDirection,
                        scheduledDeparturesByStopAndRoute: gtfsIndex.scheduledDeparturesByStopAndRoute,
                        journeyTrips: gtfsIndex.journeyTrips, boardings: gtfsIndex.boardings,
                        calendarText: gtfsIndex.calendarText, calendarDatesText: gtfsIndex.calendarDatesText
                    )
                    applyGTFSIndex(updated)
                    return updated
                }
            default:
                break
            }
        }
        #endif

        let resource = try findGTFSURL(in: try await getDatasetMetadata())
        var request = URLRequest(url: resource, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        if let validators = cachedGTFSValidators, validators.resource == resource, gtfsIndex != nil {
            request.setValue(validators.etag, forHTTPHeaderField: "If-None-Match")
            request.setValue(validators.lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        let (temporaryURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse else { throw T2CServiceError.invalidResponse }
        if http.statusCode == 304, let gtfsIndex { return gtfsIndex }
        guard 200..<300 ~= http.statusCode else { throw T2CServiceError.invalidResponse }

        let index = try await Task.detached(priority: .utility) {
            try self.buildGTFSIndex(archiveURL: temporaryURL)
        }.value
        do {
            try prepareStorageDirectory()
            try Data(contentsOf: temporaryURL).write(to: storedArchive, options: .atomic)
            cachedGTFSValidators = GTFSValidators(
                resource: resource, etag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified")
            )
            saveCatalog(index)
        } catch {
            cachedGTFSValidators = nil
            print("Clermontard : copie locale du réseau non enregistrée.")
        }
        gtfsResourceURL = resource
        applyGTFSIndex(index)
        return index
    }

    private func applyGTFSIndex(_ index: GTFSIndex) {
        gtfsIndex = index
        gtfsIndexDate = .now
        shapesGeneration += 1
        lineShapeCache.removeAll()
        journeyDepartureCache.removeAll()
    }

    private func getDatasetMetadata() async throws
        -> DatasetMetadata {

        let request = URLRequest(url: datasetURL, timeoutInterval: 12)
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse =
                response as? HTTPURLResponse,
              200..<300 ~= httpResponse.statusCode
        else {
            throw T2CServiceError.invalidResponse
        }

        return try JSONDecoder().decode(
            DatasetMetadata.self,
            from: data
        )
    }

    private func findGTFSURL(
        in metadata: DatasetMetadata
    ) throws -> URL {

        var candidates:
            [(score: Int, url: URL)] = []

        for resource in metadata.resources {

            let format =
                resource.format?
                    .lowercased()
                ?? ""

            let title =
                resource.title?
                    .lowercased()
                ?? ""

            let mime =
                resource.mime?
                    .lowercased()
                ?? ""

            let type =
                resource.type?
                    .lowercased()
                ?? ""

            let isGTFS =
                format == "gtfs"
                || title == "gtfs"
                || (
                    format == "zip"
                    && title.contains("gtfs")
                )
                || (
                    mime == "application/zip"
                    && title.contains("gtfs")
                )

            guard isGTFS else {
                continue
            }

            guard
                let rawURL =
                    resource.latest
                    ?? resource.url,
                let url =
                    URL(string: rawURL)
            else {
                continue
            }

            var score = 0

            if type == "main" {
                score += 20
            }

            if format == "zip"
                || mime == "application/zip" {
                score += 10
            }

            candidates.append(
                (
                    score: score,
                    url: url
                )
            )
        }

        guard let best =
                candidates.max(
                    by: {
                        $0.score < $1.score
                    }
                )
        else {
            throw T2CServiceError.gtfsNotFound
        }

        return best.url
    }

    // MARK: - Construction index GTFS

    nonisolated private func buildGTFSIndex(
        archiveURL: URL
    ) throws -> GTFSIndex {

        let archive = try Archive(
            url: archiveURL,
            accessMode: .read
        )

        let routesText =
            try extractText(
                "routes.txt",
                from: archive
            )

        let stopsText =
            try extractText(
                "stops.txt",
                from: archive
            )

        let tripsText =
            try extractText(
                "trips.txt",
                from: archive
            )

        let calendarText = archive["calendar.txt"] == nil ? "" : try extractText("calendar.txt", from: archive)
        let calendarDatesText = archive["calendar_dates.txt"] == nil
            ? "" : try extractText("calendar_dates.txt", from: archive)
        guard !calendarText.isEmpty || !calendarDatesText.isEmpty else { throw T2CServiceError.invalidGTFS }

        let lines =
            parseRoutesCSV(
                routesText
            )

        let stops =
            parseStopsCSV(
                stopsText
            )

        let allowedRouteIDs = Set(lines.map(\.routeID))

        let rawTrips = parseTripsCSV(tripsText).filter {
            allowedRouteIDs.contains($0.value.routeID)
        }

        // Le flux GTFS conserve parfois AvanC-Breuil comme girouette de la
        // E7, mais son terminus voyageurs est Gaillard.
        let e7RouteIDs = Set(lines.filter {
            normalize($0.shortName) == "e7"
        }.map(\.routeID))
        let trips = rawTrips.mapValues { trip in
            guard e7RouteIDs.contains(trip.routeID),
                  normalize(trip.headsign).contains("avancbreuil") else {
                return trip
            }
            return TripInfo(
                routeID: trip.routeID,
                serviceID: trip.serviceID,
                shapeID: trip.shapeID,
                directionID: trip.directionID,
                headsign: "Gaillard"
            )
        }

        let directions =
            buildDirections(
                trips: trips
            )

        let activeServiceDates = buildActiveServiceDates(
            calendarText: calendarText,
            calendarDatesText: calendarDatesText,
            around: .now
        )

        let routeData =
            try buildRouteStopsStreaming(
                archive: archive,
                trips: trips,
                stops: stops,
                activeServiceDates: activeServiceDates
            )

        let routeStops = routeData.stops
        let stations = buildStations(text: stopsText, lines: lines, routesByStop: routeData.routesByStop)
        guard !lines.isEmpty, !stations.isEmpty, !routeStops.isEmpty else { throw T2CServiceError.invalidGTFS }

        return GTFSIndex(
            stations: stations,
            lines: lines,
            directionsByRoute:
                directions,
            stopsByDirection:
                routeStops,
            scheduledDeparturesByStopAndRoute:
                routeData.departures,
            journeyTrips: routeData.journeyTrips,
            boardings: routeData.boardings,
            calendarText: calendarText,
            calendarDatesText: calendarDatesText
        )
    }

    nonisolated private func buildStations(
        text: String, lines: [T2CLine], routesByStop: [String: Set<String>]
    ) -> [NearbyStation] {
        let rows = parseCSV(text)
        guard let first = rows.first else { return [] }
        let headers = normalizedHeaders(first)
        var stations: [NearbyStation] = []
        var indicesByName: [String: [Int]] = [:]
        for row in rows.dropFirst() {
            let id = value(row, at: headers.firstIndex(of: "stop_id"))
            guard let routes = routesByStop[id], !routes.isEmpty else { continue }
            let name = value(row, at: headers.firstIndex(of: "stop_name"))
            let parent = value(row, at: headers.firstIndex(of: "parent_station"))
            let lat = Double(value(row, at: headers.firstIndex(of: "stop_lat")))
            let lon = Double(value(row, at: headers.firstIndex(of: "stop_lon")))
            let platform = StationPlatform(id: id, latitude: lat, longitude: lon, routeIDs: routes)
            let key = parent.isEmpty ? normalize(name) : "parent:" + parent
            let existing = (indicesByName[key] ?? []).first { index in
                if !parent.isEmpty { return true }
                guard let lat, let lon, let other = stations[index].platforms.first,
                      let otherLat = other.latitude, let otherLon = other.longitude else { return false }
                let north = (lat - otherLat) * 111_320
                let east = (lon - otherLon) * 111_320 * cos(lat * .pi / 180)
                return hypot(north, east) < 300
            }
            let serving = lines.filter { routes.contains($0.routeID) }
            if let index = existing {
                stations[index].platforms.append(platform)
                stations[index].lines = Array(Set(stations[index].lines + serving)).sorted {
                    $0.shortName.localizedStandardCompare($1.shortName) == .orderedAscending
                }
            } else {
                indicesByName[key, default: []].append(stations.count)
                stations.append(NearbyStation(id: id, name: name.isEmpty ? id : name, platforms: [platform], lines: serving))
            }
        }
        return stations.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    nonisolated private func forEachStopTimesLine(
        in archive: Archive, consume: (String) -> Void
    ) throws {
        let filename = "stop_times.txt"
        guard let entry = archive[filename] else { throw T2CServiceError.gtfsFileNotFound(filename) }
        var pending = Data()

        func consumeLine(_ bytes: Data) throws {
            let line = bytes.last == 13 ? bytes.dropLast() : bytes[...]
            guard let text = String(bytes: line, encoding: .utf8) else { throw T2CServiceError.invalidGTFS }
            if !text.isEmpty { consume(text) }
        }

        let checksum = try archive.extract(entry) { chunk in
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 10) {
                if pending.isEmpty {
                    try consumeLine(chunk[start..<newline])
                } else {
                    pending.append(contentsOf: chunk[start..<newline])
                    try consumeLine(pending)
                    pending.removeAll(keepingCapacity: true)
                }
                start = chunk.index(after: newline)
            }
            pending.append(contentsOf: chunk[start...])
        }
        guard checksum == entry.checksum else { throw Archive.ArchiveError.invalidCRC32 }
        try consumeLine(pending)
    }

    nonisolated private func extractText(
        _ filename: String,
        from archive: Archive
    ) throws -> String {

        guard let entry =
                archive[filename]
        else {
            throw T2CServiceError.gtfsFileNotFound(
                filename
            )
        }

        var data = Data()

        let checksum = try archive.extract(entry) { chunk in
            data.append(chunk)
        }
        guard checksum == entry.checksum else { throw Archive.ArchiveError.invalidCRC32 }

        guard let text =
                String(
                    data: data,
                    encoding: .utf8
                )
        else {
            throw T2CServiceError.invalidGTFS
        }

        return text
    }

    // MARK: - Routes

    nonisolated private func parseRoutesCSV(
        _ text: String
    ) -> [T2CLine] {

        let rows = parseCSV(text)

        guard let firstRow =
                rows.first
        else {
            return []
        }

        let headers =
            normalizedHeaders(
                firstRow
            )

        guard
            let routeIDIndex =
                headers.firstIndex(
                    of: "route_id"
                ),
            let shortNameIndex =
                headers.firstIndex(
                    of: "route_short_name"
                )
        else {
            return []
        }

        let longNameIndex =
            headers.firstIndex(
                of: "route_long_name"
            )

        let colorIndex =
            headers.firstIndex(
                of: "route_color"
            )

        let textColorIndex =
            headers.firstIndex(
                of: "route_text_color"
            )

        var result: [T2CLine] = []

        for row in rows.dropFirst() {

            let routeID =
                value(
                    row,
                    at: routeIDIndex
                )

            let shortName =
                value(
                    row,
                    at: shortNameIndex
                )

            guard
                !routeID.isEmpty,
                !shortName.isEmpty
            else {
                continue
            }

            // Exclude school/internal routes before building the stop catalogue.
            if shouldHideLine(shortName) { continue }

            let longName =
                value(
                    row,
                    at: longNameIndex
                )

            var color =
                value(
                    row,
                    at: colorIndex
                )

            var textColor =
                value(
                    row,
                    at: textColorIndex
                )

            if color.isEmpty {
                color = "3478F6"
            }

            if textColor.isEmpty {
                textColor = "FFFFFF"
            }

            if !color.hasPrefix("#") {
                color = "#\(color)"
            }

            if !textColor.hasPrefix("#") {
                textColor = "#\(textColor)"
            }

            result.append(
                T2CLine(
                    routeID: routeID,
                    shortName: shortName,
                    longName: longName,
                    colorHex: color,
                    textColorHex: textColor,
                    routeType: Int(value(row, at: headers.firstIndex(of: "route_type"))) ?? 3
                )
            )
        }

        var unique:
            [String: T2CLine] = [:]

        for line in result {
            unique[line.routeID] = line
        }

        return unique.values.sorted {

            $0.shortName
                .localizedStandardCompare(
                    $1.shortName
                )
                == .orderedAscending
        }
    }

    nonisolated private func shouldHideLine(
        _ shortName: String
    ) -> Bool {

        let cleaned =
            shortName
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                .uppercased()

        // Lignes scolaires / internes
        if cleaned.hasPrefix("LS") {
            return true
        }

        // 110, 120, 130 ... 430 etc.
        if let numeric =
                Int(cleaned),
           numeric >= 100 {
            return true
        }

        return false
    }

    // MARK: - Stops

    nonisolated private func parseStopsCSV(
        _ text: String
    ) -> [String: String] {

        let rows = parseCSV(text)

        guard let firstRow =
                rows.first
        else {
            return [:]
        }

        let headers =
            normalizedHeaders(
                firstRow
            )

        guard
            let stopIDIndex =
                headers.firstIndex(
                    of: "stop_id"
                ),
            let stopNameIndex =
                headers.firstIndex(
                    of: "stop_name"
                )
        else {
            return [:]
        }

        var result:
            [String: String] = [:]

        for row in rows.dropFirst() {

            let stopID =
                value(
                    row,
                    at: stopIDIndex
                )

            let stopName =
                value(
                    row,
                    at: stopNameIndex
                )

            guard !stopID.isEmpty else {
                continue
            }

            result[stopID] =
                stopName.isEmpty
                ? stopID
                : stopName
        }

        return result
    }

    // MARK: - Trips

    nonisolated private func parseTripsCSV(
        _ text: String
    ) -> [String: TripInfo] {

        let rows = parseCSV(text)

        guard let firstRow =
                rows.first
        else {
            return [:]
        }

        let headers =
            normalizedHeaders(
                firstRow
            )

        guard
            let tripIDIndex =
                headers.firstIndex(
                    of: "trip_id"
                ),
            let routeIDIndex =
                headers.firstIndex(
                    of: "route_id"
                )
        else {
            return [:]
        }

        let directionIndex =
            headers.firstIndex(
                of: "direction_id"
            )

        let headsignIndex =
            headers.firstIndex(
                of: "trip_headsign"
            )

        let serviceIDIndex = headers.firstIndex(of: "service_id")
        let shapeIDIndex = headers.firstIndex(of: "shape_id")

        var result:
            [String: TripInfo] = [:]

        for row in rows.dropFirst() {

            let tripID =
                value(
                    row,
                    at: tripIDIndex
                )

            let routeID =
                value(
                    row,
                    at: routeIDIndex
                )

            guard
                !tripID.isEmpty,
                !routeID.isEmpty
            else {
                continue
            }

            let directionID =
                value(
                    row,
                    at: directionIndex
                )

            let headsign =
                value(
                    row,
                    at: headsignIndex
                )

            result[tripID] =
                TripInfo(
                    routeID: routeID,
                    serviceID: value(row, at: serviceIDIndex),
                    shapeID: value(row, at: shapeIDIndex),
                    directionID:
                        directionID,
                    headsign:
                        headsign
                )
        }

        return result
    }

    nonisolated private func buildLineShapes(
        routeID: String,
        tripsText: String,
        shapesText: String
    ) -> [T2CLineShape] {
        let descriptors = parseTripsCSV(tripsText).values
            .filter { $0.routeID == routeID && !$0.shapeID.isEmpty }

        var descriptorByShape: [String: TripInfo] = [:]
        for descriptor in descriptors where descriptorByShape[descriptor.shapeID] == nil {
            descriptorByShape[descriptor.shapeID] = descriptor
        }
        guard !descriptorByShape.isEmpty else { return [] }

        var shapeIDIndex: Int?
        var latitudeIndex: Int?
        var longitudeIndex: Int?
        var sequenceIndex: Int?
        var readHeader = false
        var pointsByShape: [String: [(sequence: Int, point: T2CShapePoint)]] = [:]

        shapesText.enumerateLines { line, _ in
            let row = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            if !readHeader {
                let headers = self.normalizedHeaders(row)
                shapeIDIndex = headers.firstIndex(of: "shape_id")
                latitudeIndex = headers.firstIndex(of: "shape_pt_lat")
                longitudeIndex = headers.firstIndex(of: "shape_pt_lon")
                sequenceIndex = headers.firstIndex(of: "shape_pt_sequence")
                readHeader = true
                return
            }
            let shapeID = self.value(row, at: shapeIDIndex)
            guard descriptorByShape[shapeID] != nil,
                  let latitude = Double(self.value(row, at: latitudeIndex)),
                  let longitude = Double(self.value(row, at: longitudeIndex)) else { return }
            let sequence = Int(self.value(row, at: sequenceIndex)) ?? Int.max
            pointsByShape[shapeID, default: []].append((sequence, T2CShapePoint(latitude: latitude, longitude: longitude)))
        }

        // Plusieurs courses réutilisent des géométries proches, mais certaines
        // lignes ont aussi de vraies variantes de parcours pour une même
        // destination. On déduplique donc par géométrie plutôt que de supprimer
        // ces branches utiles.
        var bestByVariant: [String: T2CLineShape] = [:]
        for (shapeID, values) in pointsByShape {
            guard let descriptor = descriptorByShape[shapeID] else { continue }
            let points = values.sorted { $0.sequence < $1.sequence }.map(\.point)
            guard points.count > 1 else { continue }
            let sampleIndexes = [0, points.count / 4, points.count / 2, (points.count * 3) / 4, points.count - 1]
            let geometryKey = sampleIndexes.map { index in
                let point = points[index]
                return String(format: "%.3f,%.3f", point.latitude, point.longitude)
            }.joined(separator: "|")
            let key = descriptor.directionID + "|" + normalize(descriptor.headsign) + "|" + geometryKey
            let maximumPointCount = 600
            let stride = max(1, Int(ceil(Double(points.count) / Double(maximumPointCount))))
            var reducedPoints = Swift.stride(from: 0, to: points.count, by: stride).map { points[$0] }
            if reducedPoints.last != points.last, let last = points.last { reducedPoints.append(last) }
            let candidate = T2CLineShape(
                id: shapeID,
                directionID: descriptor.directionID,
                destination: descriptor.headsign,
                points: reducedPoints
            )
            if candidate.points.count > (bestByVariant[key]?.points.count ?? 0) {
                bestByVariant[key] = candidate
            }
        }
        // Un seul parcours officiel par sens/destination. Le plus complet
        // conserve les arrêts voyageurs des courses régulières, sans créer la
        // superposition illisible de plusieurs variantes.
        let limited = Dictionary(grouping: bestByVariant.values) {
            $0.directionID + "|" + normalize($0.destination)
        }.values.compactMap { variants in
            variants.max { approximateLength(of: $0) < approximateLength(of: $1) }
        }
        return limited.sorted {
            if $0.directionID != $1.directionID { return $0.directionID < $1.directionID }
            return $0.destination.localizedStandardCompare($1.destination) == .orderedAscending
        }
    }

    nonisolated private func approximateLength(of shape: T2CLineShape) -> Double {
        guard shape.points.count > 1 else { return 0 }
        return zip(shape.points, shape.points.dropFirst()).reduce(0) { total, pair in
            let latitude = (pair.0.latitude + pair.1.latitude) * .pi / 360
            let latitudeDelta = pair.1.latitude - pair.0.latitude
            let longitudeDelta = (pair.1.longitude - pair.0.longitude) * cos(latitude)
            return total + hypot(latitudeDelta, longitudeDelta)
        }
    }

    nonisolated private var parisCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "fr_FR")
        calendar.timeZone = TimeZone(identifier: "Europe/Paris")!
        return calendar
    }

    nonisolated private func serviceDayStart(_ date: Date) -> Date? {
        parisCalendar.date(bySettingHour: 12, minute: 0, second: 0, of: date)?
            .addingTimeInterval(-12 * 3600)
    }

    nonisolated private func gtfsSeconds(_ value: String) -> TimeInterval? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let hours = Int(parts[0]), hours >= 0,
              let minutes = Int(parts[1]), (0...59).contains(minutes),
              let seconds = Int(parts[2]), (0...59).contains(seconds) else { return nil }
        return TimeInterval(hours) * 3600 + TimeInterval(minutes * 60 + seconds)
    }

    nonisolated private func buildActiveServiceDates(
        calendarText: String,
        calendarDatesText: String,
        around date: Date
    ) -> [String: [Date]] {
        let calendar = parisCalendar
        let dates = (-1...1).compactMap { calendar.date(byAdding: .day, value: $0, to: date) }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyyMMdd"

        let weekdayColumn = [
            1: "sunday", 2: "monday", 3: "tuesday", 4: "wednesday",
            5: "thursday", 6: "friday", 7: "saturday"
        ]
        var active: [String: Set<String>] = [:]
        let calendarRows = parseCSV(calendarText)
        if let header = calendarRows.first {
            let headers = normalizedHeaders(header)
            for row in calendarRows.dropFirst() {
                let serviceID = value(row, at: headers.firstIndex(of: "service_id"))
                let start = value(row, at: headers.firstIndex(of: "start_date"))
                let end = value(row, at: headers.firstIndex(of: "end_date"))
                guard !serviceID.isEmpty else { continue }
                for candidate in dates {
                    let code = formatter.string(from: candidate)
                    let weekday = calendar.component(.weekday, from: candidate)
                    guard code >= start, code <= end,
                          let column = weekdayColumn[weekday],
                          value(row, at: headers.firstIndex(of: column)) == "1" else { continue }
                    active[serviceID, default: []].insert(code)
                }
            }
        }

        let exceptionRows = parseCSV(calendarDatesText)
        if let header = exceptionRows.first {
            let headers = normalizedHeaders(header)
            let relevantCodes = Set(dates.map { formatter.string(from: $0) })
            for row in exceptionRows.dropFirst() {
                let serviceID = value(row, at: headers.firstIndex(of: "service_id"))
                let code = value(row, at: headers.firstIndex(of: "date"))
                guard relevantCodes.contains(code), !serviceID.isEmpty else { continue }
                switch value(row, at: headers.firstIndex(of: "exception_type")) {
                case "1":
                    active[serviceID, default: []].insert(code)
                case "2":
                    active[serviceID]?.remove(code)
                default:
                    break
                }
            }
        }

        return active.mapValues { codes in
            codes.compactMap { formatter.date(from: $0) }.sorted()
        }
    }

    // MARK: - Directions

    nonisolated private func buildDirections(
        trips: [String: TripInfo]
    ) -> [String: [T2CDirection]] {

        var values:
            [String: [String: T2CDirection]] = [:]

        for trip in trips.values {

            guard
                !trip.headsign.isEmpty
            else {
                continue
            }

            let direction =
                T2CDirection(
                    directionID:
                        trip.directionID,
                    name:
                        trip.headsign
                )

            values[
                trip.routeID,
                default: [:]
            ][direction.id] = direction
        }

        var result:
            [String: [T2CDirection]] = [:]

        for (
            routeID,
            directions
        ) in values {

            result[routeID] =
                directions.values.sorted {

                    $0.name
                        .localizedStandardCompare(
                            $1.name
                        )
                        == .orderedAscending
                }
        }

        return result
    }

    // MARK: - Stops par direction

    /// `stop_times.txt` is the largest GTFS file. Processing each row as it is
    /// decoded avoids retaining hundreds of thousands of temporary arrays.
    nonisolated private func buildRouteStopsStreaming(
        archive: Archive,
        trips: [String: TripInfo],
        stops: [String: String],
        activeServiceDates: [String: [Date]]
    ) throws -> GTFSRouteData {
        var tripIDIndex: Int?
        var stopIDIndex: Int?
        var sequenceIndex: Int?
        var departureTimeIndex: Int?
        var pickupTypeIndex: Int?
        var arrivalTimeIndex: Int?
        var dropOffIndex: Int?
        var hasReadHeader = false
        // Un même sens contient de nombreux voyages (journée, renforts et
        // services partiels). Les mélanger arrêt par arrêt produit un parcours
        // qui n'existe pas. Le plan de ligne conserve un parcours représentatif.
        var bestTripByDirection: [String: [StopSequence]] = [:]
        var stopsByTrip: [String: [GTFSTripStop]] = [:]
        var tripOrder: [String] = []
        var scheduledDepartures: [String: [GTFSScheduledDeparture]] = [:]
        var journeyTrips: [String: GTFSTripSchedule] = [:]
        var boardings: [String: [GTFSBoarding]] = [:]
        var routesByStop: [String: Set<String>] = [:]
        let serviceStarts = activeServiceDates.mapValues { $0.compactMap(serviceDayStart) }

        try forEachStopTimesLine(in: archive) { line in
            // GTFS stop_times fields are identifiers, times and numeric flags;
            // they contain no free-text commas. This avoids slow Character-by-
            // Character parsing of the 16 MB file on a physical iPhone.
            let row = line.split(
                separator: ",",
                omittingEmptySubsequences: false
            ).map(String.init)

            if !hasReadHeader {
                let headers = self.normalizedHeaders(row)
                tripIDIndex = headers.firstIndex(of: "trip_id")
                stopIDIndex = headers.firstIndex(of: "stop_id")
                sequenceIndex = headers.firstIndex(of: "stop_sequence")
                departureTimeIndex = headers.firstIndex(of: "departure_time")
                pickupTypeIndex = headers.firstIndex(of: "pickup_type")
                arrivalTimeIndex = headers.firstIndex(of: "arrival_time")
                dropOffIndex = headers.firstIndex(of: "drop_off_type")
                hasReadHeader = true
                return
            }

            guard let tripIDIndex, let stopIDIndex else { return }
            let tripID = self.value(row, at: tripIDIndex)
            let stopID = self.value(row, at: stopIDIndex)
            guard trips[tripID] != nil, stops[stopID] != nil,
                  let sequence = Int(self.value(row, at: sequenceIndex)) else { return }
            let pickup = self.value(row, at: pickupTypeIndex)
            let dropOff = self.value(row, at: dropOffIndex)
            if stopsByTrip[tripID] == nil { tripOrder.append(tripID) }
            stopsByTrip[tripID, default: []].append(GTFSTripStop(
                stopID: stopID, sequence: sequence,
                arrival: self.gtfsSeconds(self.value(row, at: arrivalTimeIndex)),
                departure: self.gtfsSeconds(self.value(row, at: departureTimeIndex)),
                canBoard: pickup.isEmpty || pickup == "0",
                canAlight: dropOff.isEmpty || dropOff == "0"
            ))
        }

        for tripID in tripOrder {
            guard let trip = trips[tripID], let stopTimes = stopsByTrip[tripID] else { continue }
            var ordered = stopTimes.sorted { $0.sequence < $1.sequence }
            if normalize(trip.headsign) == "gaillard",
               let terminus = ordered.firstIndex(where: { normalize(stops[$0.stopID] ?? "") == "gaillard" }) {
                ordered = Array(ordered[...terminus])
            }
            guard ordered.count >= 2,
                  zip(ordered, ordered.dropFirst()).allSatisfy({ $0.sequence < $1.sequence }) else { continue }
            journeyTrips[tripID] = GTFSTripSchedule(info: trip, stops: ordered)
            let directionKey = makeDirectionKey(
                routeID: trip.routeID, directionID: trip.directionID, directionName: trip.headsign
            )
            let previous = bestTripByDirection[directionKey, default: []]
            let stopCount = Set(ordered.map(\.stopID)).count
            let previousCount = Set(previous.map(\.stopID)).count
            if stopCount > previousCount
                || (stopCount == previousCount && (ordered.last?.sequence ?? 0) > (previous.last?.sequence ?? 0)) {
                bestTripByDirection[directionKey] = ordered.map {
                    StopSequence(
                        stopID: $0.stopID, name: stops[$0.stopID] ?? $0.stopID, sequence: $0.sequence,
                        directionID: trip.directionID, directionName: trip.headsign
                    )
                }
            }

            for (offset, stop) in ordered.enumerated() {
                routesByStop[stop.stopID, default: []].insert(trip.routeID)
                guard stop.canBoard, offset < ordered.count - 1, let departure = stop.departure else { continue }
                let key = stop.stopID + "|" + trip.routeID
                boardings[key, default: []].append(GTFSBoarding(tripID: tripID, stopIndex: offset, departure: departure))
                for serviceStart in serviceStarts[trip.serviceID] ?? [] {
                    scheduledDepartures[key, default: []].append(GTFSScheduledDeparture(
                        tripID: tripID, destination: trip.headsign, dueAt: serviceStart.addingTimeInterval(departure)
                    ))
                }
            }
        }

        let canonicalStops: [String: [T2CStop]] = bestTripByDirection.mapValues { canonical in
            var seenStops = Set<String>()
            return canonical.compactMap { stop -> T2CStop? in
                guard seenStops.insert(stop.stopID).inserted else { return nil }
                return T2CStop(
                    stopID: stop.stopID,
                    name: stop.name,
                    directionID: stop.directionID,
                    directionName: stop.directionName
                )
            }
        }
        return GTFSRouteData(
            stops: canonicalStops,
            departures: scheduledDepartures.mapValues { $0.sorted { $0.dueAt < $1.dueAt } },
            journeyTrips: journeyTrips, boardings: boardings, routesByStop: routesByStop
        )
    }

    private func buildRouteStops(
        stopTimesText: String,
        trips: [String: TripInfo],
        stops: [String: String]
    ) -> [String: [T2CStop]] {

        let rows =
            parseCSV(
                stopTimesText
            )

        guard let firstRow =
                rows.first
        else {
            return [:]
        }

        let headers =
            normalizedHeaders(
                firstRow
            )

        guard
            let tripIDIndex =
                headers.firstIndex(
                    of: "trip_id"
                ),
            let stopIDIndex =
                headers.firstIndex(
                    of: "stop_id"
                )
        else {
            return [:]
        }

        let sequenceIndex =
            headers.firstIndex(
                of: "stop_sequence"
            )

        var collected:
            [
                String:
                [String: StopSequence]
            ] = [:]

        for row in rows.dropFirst() {

            let tripID =
                value(
                    row,
                    at: tripIDIndex
                )

            let stopID =
                value(
                    row,
                    at: stopIDIndex
                )

            guard
                let trip =
                    trips[tripID],
                !stopID.isEmpty
            else {
                continue
            }

            let sequence =
                Int(
                    value(
                        row,
                        at: sequenceIndex
                    )
                )
                ?? Int.max

            let key =
                makeDirectionKey(
                    routeID:
                        trip.routeID,
                    directionID:
                        trip.directionID,
                    directionName:
                        trip.headsign
                )

            let previous =
                collected[key]?[stopID]

            if previous == nil
                || sequence < previous!.sequence {

                collected[
                    key,
                    default: [:]
                ][stopID] =
                    StopSequence(
                        stopID: stopID,
                        name:
                            stops[stopID]
                            ?? stopID,
                        sequence:
                            sequence,
                        directionID:
                            trip.directionID,
                        directionName:
                            trip.headsign
                    )
            }
        }

        var result:
            [String: [T2CStop]] = [:]

        for (
            key,
            stopDictionary
        ) in collected {

            result[key] =
                stopDictionary
                    .values
                    .sorted {
                        $0.sequence
                            < $1.sequence
                    }
                    .map {

                        T2CStop(
                            stopID:
                                $0.stopID,
                            name:
                                $0.name,
                            directionID:
                                $0.directionID,
                            directionName:
                                $0.directionName
                        )
                    }
        }

        return result
    }

    // MARK: - Timetable helpers

    private func matchesLine(
        _ value: String?,
        line: T2CLine
    ) -> Bool {

        guard let value else {
            return false
        }

        let left =
            normalize(value)

        return left
            == normalize(
                line.routeID
            )
            || left
            == normalize(
                line.shortName
            )
    }

    private func parseT2CDate(
        _ value: String?
    ) -> Date? {

        guard
            let value,
            !value.isEmpty
        else {
            return nil
        }

        let formatter =
            DateFormatter()

        formatter.locale =
            Locale(
                identifier: "fr_FR"
            )

        formatter.timeZone =
            TimeZone(
                identifier:
                    "Europe/Paris"
            )

        formatter.dateFormat =
            "yyyy-MM-dd HH:mm:ss"

        return formatter.date(
            from: value
        )
    }

    private func cleanHTML(
        _ value: String
    ) -> String {

        value
            .replacingOccurrences(
                of: "<[^>]+>",
                with: " ",
                options:
                    .regularExpression
            )
            .replacingOccurrences(
                of: "&nbsp;",
                with: " "
            )
            .replacingOccurrences(
                of: "&amp;",
                with: "&"
            )
            .replacingOccurrences(
                of: "&#39;",
                with: "'"
            )
            .replacingOccurrences(
                of: "&quot;",
                with: "\""
            )
            .replacingOccurrences(
                of: "\\s+",
                with: " ",
                options:
                    .regularExpression
            )
            .trimmingCharacters(
                in:
                    .whitespacesAndNewlines
            )
    }

    nonisolated private func normalize(
        _ value: String
    ) -> String {

        value
            .folding(
                options: [
                    .diacriticInsensitive,
                    .caseInsensitive
                ],
                locale:
                    Locale(
                        identifier:
                            "fr_FR"
                    )
            )
            .trimmingCharacters(
                in:
                    .whitespacesAndNewlines
            )
    }

    // MARK: - CSV

    nonisolated private func normalizedHeaders(
        _ row: [String]
    ) -> [String] {

        row.map {

            $0
                .replacingOccurrences(
                    of: "\u{feff}",
                    with: ""
                )
                .trimmingCharacters(
                    in:
                        .whitespacesAndNewlines
                )
        }
    }

    nonisolated private func value(
        _ row: [String],
        at index: Int?
    ) -> String {

        guard
            let index,
            row.indices.contains(
                index
            )
        else {
            return ""
        }

        return row[index]
            .trimmingCharacters(
                in:
                    .whitespacesAndNewlines
            )
    }

    nonisolated private func parseCSV(
        _ text: String
    ) -> [[String]] {

        var rows:
            [[String]] = []

        var row:
            [String] = []

        var field = ""

        var insideQuotes = false

        var index =
            text.startIndex

        while index < text.endIndex {

            let character =
                text[index]

            if character == "\"" {

                let nextIndex =
                    text.index(
                        after: index
                    )

                if insideQuotes,
                   nextIndex
                    < text.endIndex,
                   text[nextIndex]
                    == "\"" {

                    field.append("\"")

                    index =
                        nextIndex

                } else {

                    insideQuotes.toggle()
                }

            } else if character == ","
                        && !insideQuotes {

                row.append(field)

                field = ""

            } else if character == "\n"
                        && !insideQuotes {

                row.append(field)

                if !row.allSatisfy({
                    $0.isEmpty
                }) {
                    rows.append(row)
                }

                row = []

                field = ""

            } else if character != "\r" {

                field.append(
                    character
                )
            }

            index =
                text.index(
                    after: index
                )
        }

        if !field.isEmpty
            || !row.isEmpty {

            row.append(field)

            rows.append(row)
        }

        return rows
    }

    private func forEachCSVRow(
        in text: String,
        body: ([String]) -> Void
    ) {
        var row: [String] = []
        var field = ""
        var insideQuotes = false
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]

            if character == "\"" {
                let nextIndex = text.index(after: index)
                if insideQuotes,
                   nextIndex < text.endIndex,
                   text[nextIndex] == "\"" {
                    field.append("\"")
                    index = nextIndex
                } else {
                    insideQuotes.toggle()
                }
            } else if character == "," && !insideQuotes {
                row.append(field)
                field.removeAll(keepingCapacity: true)
            } else if character == "\n" && !insideQuotes {
                row.append(field)
                if !row.allSatisfy({ $0.isEmpty }) { body(row) }
                row.removeAll(keepingCapacity: true)
                field.removeAll(keepingCapacity: true)
            } else if character != "\r" {
                field.append(character)
            }

            index = text.index(after: index)
        }

        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            body(row)
        }
    }

    private func passengerDestination(_ destination: String?, for line: T2CLine) -> String? {
        guard normalize(line.shortName) == "e7",
              let destination,
              normalize(destination).contains("avancbreuil") else {
            return destination
        }
        return "Gaillard"
    }

    nonisolated private func makeDirectionKey(
        routeID: String,
        directionID: String,
        directionName: String
    ) -> String {

        [
            routeID,
            directionID,
            normalize(
                directionName
            )
        ]
        .joined(
            separator: "|"
        )
    }
}

// MARK: - GTFS internes

private nonisolated struct GTFSCatalog: Codable {
    let archiveDate: Date
    let lines: [T2CLine]
    let stations: [NearbyStation]
    let validators: GTFSValidators?
}

private nonisolated struct GTFSValidators: Codable {
    let resource: URL
    let etag: String?
    let lastModified: String?
}

private struct GTFSIndex: Sendable {

    let stations: [NearbyStation]

    let lines: [T2CLine]

    let directionsByRoute:
        [String: [T2CDirection]]

    let stopsByDirection:
        [String: [T2CStop]]

    let scheduledDeparturesByStopAndRoute:
        [String: [GTFSScheduledDeparture]]
    let journeyTrips: [String: GTFSTripSchedule]
    let boardings: [String: [GTFSBoarding]]
    let calendarText: String
    let calendarDatesText: String
}

private struct GTFSRouteData {
    let stops: [String: [T2CStop]]
    let departures: [String: [GTFSScheduledDeparture]]
    let journeyTrips: [String: GTFSTripSchedule]
    let boardings: [String: [GTFSBoarding]]
    let routesByStop: [String: Set<String>]
}

private struct GTFSTripSchedule: Sendable {
    let info: TripInfo
    let stops: [GTFSTripStop]
}

private struct GTFSTripStop: Sendable {
    let stopID: String
    let sequence: Int
    let arrival: TimeInterval?
    let departure: TimeInterval?
    let canBoard: Bool
    let canAlight: Bool
}

private nonisolated struct GTFSBoarding: Hashable, Sendable {
    let tripID: String
    let stopIndex: Int
    let departure: TimeInterval
}

private nonisolated struct JourneyRunKey: Hashable, Codable {
    let tripID: String
    let serviceStart: Date
}

private struct JourneyTripUpdate {
    let timestamp: Date
    var unavailable = false
    var skippedStops: Set<Int> = []
    var arrivals: [Int: Date] = [:]
    var departures: [Int: Date] = [:]
}

private nonisolated struct JourneyOccurrence: Hashable {
    let boarding: GTFSBoarding
    let serviceStart: Date
    let departureAt: Date
}

private struct TripInfo: Sendable {

    let routeID: String
    let serviceID: String
    let shapeID: String
    let directionID: String
    let headsign: String
}

struct T2CShapePoint: Sendable, Hashable {
    let latitude: Double
    let longitude: Double
}

struct T2CLineShape: Identifiable, Sendable {
    let id: String
    let directionID: String
    let destination: String
    let points: [T2CShapePoint]
}

private struct GTFSScheduledDeparture: Sendable {
    let tripID: String
    let destination: String
    let dueAt: Date
}

private struct StopSequence {

    let stopID: String
    let name: String

    let sequence: Int

    let directionID: String
    let directionName: String
}

private nonisolated struct JourneyPattern: Hashable {
    let lineID: String
    let stationIDs: [String]
}

private struct JourneyCandidateLeg {
    let line: T2CLine
    let origin: NearbyStation
    let destination: NearbyStation
    let walkBefore: T2CWalkingSegment?
}

private nonisolated struct JourneyRide {
    let candidate: JourneyCandidateLeg
    let tripID: String
    let boarding: StationPlatform
    let alighting: StationPlatform
    let stations: [NearbyStation]
    let direction: String
    let stopCount: Int
    let departureAt: Date
    let arrivalAt: Date
    let arrivalSource: T2CArrivalSource
    let realtimeReceivedAt: Date?
    let arrivalRealtimeAt: Date?

    var readyAfterArrival: Date {
        arrivalAt.addingTimeInterval(arrivalSource == .estimated ? 300 : 180)
    }

    func leg(walk: T2CWalkingSegment?, transferBuffer: TimeInterval?) -> T2CJourneyLeg {
        T2CJourneyLeg(
            id: "\(tripID)|\(boarding.id)|\(alighting.id)|\(Int(departureAt.timeIntervalSince1970))",
            line: candidate.line, origin: candidate.origin, destination: candidate.destination,
            stations: stations, direction: direction, stopCount: stopCount, departureAt: departureAt,
            arrivalAt: arrivalAt, isRealtime: realtimeReceivedAt != nil, transferBuffer: transferBuffer,
            walkBefore: walk, realtimeReceivedAt: realtimeReceivedAt, arrivalSource: arrivalSource,
            arrivalRealtimeAt: arrivalRealtimeAt
        )
    }
}

private struct JourneyPath {
    let lastRide: JourneyRide
    let legs: [T2CJourneyLeg]
}

private struct JourneyDepartureCache {
    let loadedAt: Date
    let departures: [T2CDeparture]
    let issue: T2CTimetableIssue?
}

// MARK: - Dataset

private nonisolated struct DatasetMetadata: Decodable {

    let resources:
        [DatasetResource]
}

private nonisolated struct DatasetResource: Decodable {

    let title: String?
    let format: String?
    let mime: String?
    let type: String?

    let latest: String?
    let url: String?
}

private nonisolated struct TimetableSnapshot: Codable {
    let receivedAt: Date
    let result: T2CTimetableResult
}

// MARK: - API QR T2C

private struct RawTimetablePayload: Sendable {
    let response: RawTimetableResponse
    let loadedAt: Date
    let dataDate: Date
}

private nonisolated struct RawTimetableResponse: Decodable, Sendable {

    let timetable:
        RawTimetableContainer?

    let message:
        [RawInfoMessage]?

    let referentialLine:
        [RawReferentialLine]?

    enum CodingKeys: String, CodingKey {
        case timetable
        case message
        case referentialLine = "referential_line"
    }
}

private nonisolated struct RawReferentialLine: Decodable, Sendable {
    let lineID: String
    let shortName: String

    enum CodingKeys: String, CodingKey {
        case lineID = "line_id"
        case shortName = "short_name"
    }
}

private nonisolated struct RawTimetableContainer: Decodable, Sendable {

    let timetable:
        [RawDeparture]?
}

private nonisolated struct RawDeparture: Decodable, Sendable {
    let tripID: String?

    let datetime: String?
    let datetimeEstimated: String?

    let departureStatus: String?

    let theoretical: Bool?

    let info: String?

    let lineID: String?

    let destination: String?

    enum CodingKeys:
        String,
        CodingKey {

        case datetime
        case tripID = "trip_id"

        case datetimeEstimated =
            "datetime_estimated"

        case departureStatus =
            "departure_status"

        case theoretical =
            "theorique"

        case info

        case lineID =
            "line_id"

        case destination
    }

    init(
        from decoder: Decoder
    ) throws {

        let container =
            try decoder.container(
                keyedBy:
                    CodingKeys.self
            )

        tripID = try? container.decode(String.self, forKey: .tripID)

        datetime =
            try? container.decode(
                String.self,
                forKey:
                    .datetime
            )

        datetimeEstimated =
            try? container.decode(
                String.self,
                forKey:
                    .datetimeEstimated
            )

        departureStatus =
            try? container.decode(
                String.self,
                forKey:
                    .departureStatus
            )

        info =
            try? container.decode(
                String.self,
                forKey:
                    .info
            )

        destination =
            try? container.decode(
                String.self,
                forKey:
                    .destination
            )

        if let string =
            try? container.decode(
                String.self,
                forKey:
                    .lineID
            ) {

            lineID = string

        } else if let int =
            try? container.decode(
                Int.self,
                forKey:
                    .lineID
            ) {

            lineID =
                String(int)

        } else {

            lineID = nil
        }

        if let bool =
            try? container.decode(
                Bool.self,
                forKey:
                    .theoretical
            ) {

            theoretical = bool

        } else if let int =
            try? container.decode(
                Int.self,
                forKey:
                    .theoretical
            ) {

            theoretical =
                int != 0

        } else if let string =
            try? container.decode(
                String.self,
                forKey:
                    .theoretical
            ) {

            theoretical =
                ["true", "1", "oui"]
                    .contains(
                        string.lowercased()
                    )

        } else {

            theoretical = nil
        }
    }
}

private nonisolated struct RawInfoMessage:
    Decodable, Sendable {

    let id: String?

    let title: String?
    let content: String?

    let validStartTime: String?
    let validUntilTime: String?

    let lineRefs: [String]?
    let stopRefs: [String]?

    enum CodingKeys:
        String,
        CodingKey {

        case id
        case title
        case content

        case validStartTime =
            "valid_start_time"

        case validUntilTime =
            "valid_until_time"

        case lineRefs =
            "list_line_ref"

        case stopRefs =
            "list_stop_point_ref"
    }

    init(
        from decoder: Decoder
    ) throws {

        let container =
            try decoder.container(
                keyedBy:
                    CodingKeys.self
            )

        if let value =
            try? container.decode(
                String.self,
                forKey: .id
            ) {

            id = value

        } else if let value =
            try? container.decode(
                Int.self,
                forKey: .id
            ) {

            id =
                String(value)

        } else {

            id = nil
        }

        title =
            try? container.decode(
                String.self,
                forKey:
                    .title
            )

        content =
            try? container.decode(
                String.self,
                forKey:
                    .content
            )

        validStartTime =
            try? container.decode(
                String.self,
                forKey:
                    .validStartTime
            )

        validUntilTime =
            try? container.decode(
                String.self,
                forKey:
                    .validUntilTime
            )

        lineRefs =
            (
                try? container.decode(
                    [String].self,
                    forKey:
                        .lineRefs
                )
            )
            ?? []

        stopRefs =
            (
                try? container.decode(
                    [String].self,
                    forKey:
                        .stopRefs
                )
            )
            ?? []
    }
}

// MARK: - Erreurs

enum T2CServiceError:
    LocalizedError {

    case invalidURL

    case invalidResponse

    case gtfsNotFound

    case gtfsFileNotFound(
        String
    )

    case invalidGTFS
    case noScheduledService

    var errorDescription:
        String? {

        switch self {

        case .invalidURL:

            return "Adresse T2C invalide."

        case .invalidResponse:

            return "Le serveur T2C n'a pas répondu correctement."

        case .gtfsNotFound:

            return "Impossible de trouver les données GTFS T2C."

        case .gtfsFileNotFound(
            let filename
        ):

            return "Le fichier \(filename) est introuvable dans le GTFS."

        case .invalidGTFS:

            return "Les données GTFS T2C sont invalides."

        case .noScheduledService:

            return "Aucun calendrier T2C disponible autour de la date choisie."
        }
    }
}
