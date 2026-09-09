import CoreLocation
import Foundation

/// A bucketed spatial index over a fixed set of coordinates, for "what's near the camera" style
/// queries.
///
/// The subway/bus overlays used to `.filter` and sort the *entire* bundled dataset — up to
/// 11,000 bus stops — on every camera update, because the map's content closure re-runs on every
/// location fix. A `CLLocation.distance(from:)` call per stop, several times a second while
/// moving, was real dropped-frame territory. This buckets items into cells once at load, so a
/// query only ever measures the handful of items near the cells the search radius actually
/// touches.
///
/// Degree-sized cells, not metre-sized: this only ever indexes NYC transit data, so the modest
/// longitude distortion at that latitude just makes cells slightly rectangular rather than
/// square — cheap to accept, versus reprojecting every query.
struct GeoGrid<Item> {
    private let cellSize: Double
    private let coordinate: (Item) -> CLLocationCoordinate2D
    private var cells: [Cell: [Item]] = [:]

    private struct Cell: Hashable { let x: Int, y: Int }

    init(items: [Item], cellSize: Double = 0.01, coordinate: @escaping (Item) -> CLLocationCoordinate2D) {
        self.cellSize = cellSize
        self.coordinate = coordinate
        for item in items {
            cells[cell(for: coordinate(item)), default: []].append(item)
        }
    }

    private func cell(for coordinate: CLLocationCoordinate2D) -> Cell {
        Cell(
            x: Int((coordinate.longitude / cellSize).rounded(.down)),
            y: Int((coordinate.latitude / cellSize).rounded(.down))
        )
    }

    /// Every item within `radiusMetres` of `center`, unsorted. Callers that want the closest N
    /// still need to sort the (small) result themselves.
    func items(within radiusMetres: CLLocationDistance, of center: CLLocationCoordinate2D) -> [Item] {
        let reach = Int((radiusMetres / 111_000 / cellSize).rounded(.up)) + 1
        let origin = cell(for: center)
        let centerLocation = CLLocation(latitude: center.latitude, longitude: center.longitude)
        var results: [Item] = []
        for dx in -reach...reach {
            for dy in -reach...reach {
                guard let bucket = cells[Cell(x: origin.x + dx, y: origin.y + dy)] else { continue }
                for item in bucket {
                    let point = coordinate(item)
                    let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
                    if centerLocation.distance(from: location) <= radiusMetres {
                        results.append(item)
                    }
                }
            }
        }
        return results
    }
}
