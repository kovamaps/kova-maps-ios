import CoreLocation
import Foundation
import Observation

/// Decides when the map is looking into a building that has floor plans, and which floor to show.
@MainActor
@Observable
final class IndoorViewModel {
    /// Floor plans only mean something once the building fills a decent part of the screen.
    static let maxCameraDistance = 1_400.0
    /// A venue must have this much mapped nearby to be worth switching the map into indoor mode.
    static let minimumFeatures = 8

    private(set) var features: [IndoorFeature] = []
    private(set) var levels: [IndoorLevel] = []
    var selectedLevel: Double?

    private let service = IndoorMapService()
    private var loadTask: Task<Void, Never>?
    private var lastCell: IndoorMapService.Cell?

    /// True while there's a venue under the camera worth drawing.
    var isShowing: Bool { !levels.isEmpty && selectedLevel != nil }

    var visibleFeatures: [IndoorFeature] {
        guard let selectedLevel else { return [] }
        return features.filter { $0.levels.contains(selectedLevel) }
    }

    func cameraChanged(center: CLLocationCoordinate2D, distance: Double) {
        guard distance <= Self.maxCameraDistance else {
            if isShowing { reset() }
            return
        }
        let cell = IndoorMapService.Cell(center)
        // One cell per request: its margin already covers a whole terminal, and firing nine
        // requests at once is what made Overpass time out.
        let neighbourhood = [cell]
        if cell != lastCell {
            lastCell = cell
            loadTask?.cancel()
            loadTask = Task { [service] in
                for needed in neighbourhood where !(await service.hasLoaded(needed)) {
                    _ = await service.load(needed)
                    if Task.isCancelled { return }
                    let all = await service.cachedFeatures(in: neighbourhood)
                    await MainActor.run { self.apply(all, around: center, distance: distance) }
                }
                let all = await service.cachedFeatures(in: neighbourhood)
                await MainActor.run { self.apply(all, around: center, distance: distance) }
            }
        } else {
            Task { [service] in
                let all = await service.cachedFeatures(in: neighbourhood)
                await MainActor.run { self.apply(all, around: center, distance: distance) }
            }
        }
    }

    /// How far from the camera centre a venue still counts as on screen. The search sheet covers
    /// the bottom of the map, so the centre often sits above the building you're looking at.
    private static func venueRadius(forCameraDistance distance: Double) -> Double {
        min(600, max(220, distance * 0.45))
    }

    private func apply(_ all: [IndoorFeature], around center: CLLocationCoordinate2D, distance: Double) {
        var seen = Set<Int64>()
        let unique = all.filter { seen.insert($0.id).inserted }
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let near = unique.filter {
            CLLocation(latitude: $0.centroid.latitude, longitude: $0.centroid.longitude).distance(from: here) < Self.venueRadius(forCameraDistance: distance)
        }
        guard near.count >= Self.minimumFeatures else {
            if isShowing { reset() }
            return
        }
        let values = Set(near.flatMap(\.levels)).sorted()
        let newLevels = values.map(IndoorLevel.init(value:))
        let previous = selectedLevel
        features = unique
        if newLevels != levels { levels = newLevels }
        if let previous, values.contains(previous) {
            selectedLevel = previous
        } else {
            // Ground floor if there is one, otherwise the floor closest to it.
            selectedLevel = values.min(by: { abs($0) < abs($1) })
        }
    }

    private func reset() {
        features = []
        levels = []
        selectedLevel = nil
    }
}

