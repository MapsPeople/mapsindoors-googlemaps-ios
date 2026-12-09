import Foundation

/// The Z indices for MP specific`Overlays` a.k.a. Layers a.k.a. Content
enum MapOverlayZIndex: Int {
    case startMapsIndoorOverlays = 1_000_000
    case endMapsIndoorOverlays = 1_499_999

    case startFloorPlanRange = 1_000_001
    case endFloorPlanRange = 1_199_999

    case startPolygonsRange = 1_200_000
    case endPolygonsRange = 1_201_999

    case startModel2DRange = 1_202_001
    case endModel2DRange = 1_205_000
    case polygonStroke = 1_202_000

    case buildingOutlineHighlight = 1_300_000
    case locationOutlineHighlight = 1_300_010
    case directionsOverlays = 1_300_020

    case startMarkerOverlay = 1_300_100
    case endMarkerOverlay = 1_300_500

    // For the user location or `blue dot, starting index will be `positioningAccuracyCircle`and ending index will be `userLocationMarker`
    case positioningAccuracyCircle = 1_300_510
    case userLocationMarker = 1_300_520

    /// The z-index of an area polygon: the larger its area, the lower, so a small room is drawn over the large one
    /// it sits in, as Mapbox orders fills (SPEX-3073). Logarithmic, so the range covers 1 m² to 10⁸ m²; always in
    /// the polygons range. An unknown area is drawn on top, as before.
    /// Quantization gives nearby areas the same z-index (about 0.9% apart); Google does not order ties.
    static func polygonZIndex(area: Double?) -> Int32 {
        let lower = startPolygonsRange.rawValue
        let upper = endPolygonsRange.rawValue
        guard let area, area.isFinite, area > 0 else { return Int32(upper) }
        let steps = (log10(1 + area) * Double(upper - lower) / 8).rounded()
        return Int32(max(lower, upper - Int(min(steps, Double(upper - lower)))))
    }
}
