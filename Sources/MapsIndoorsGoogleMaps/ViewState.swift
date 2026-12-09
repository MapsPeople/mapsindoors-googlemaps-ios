import Foundation
// Google Maps is not concurrency-annotated; `@preconcurrency` keeps its types usable across the actor
// boundaries this file crosses (the `ViewState` actor, the main actor) without per-site suppression.
@preconcurrency import GoogleMaps
@_spi(Private) import MapsIndoorsCore
import UIKit
import os

/// This enum defines which state changeing operations we have.
/// There exists a state operation for each mutable characteristic of a view model's features (marker, polygon)
enum StateOperation {
    case markerVisibility
    case markerIcon
    case markerPosition
    case markerAnchor
    case markerClickable

    case polygonVisibility
    case polygonFillColor
    case polygonStrokeColor
    case polygonStrokeWidth
    case polygonGeometry
    case polygonClickable

    case floorplanVisibility
    case floorplanStrokeColor
    case floorplanStrokeWidth
    case floorplanFillColor
    case floorplanGeometry

    case infoWindow

    case model2dVisibility
    case model2dImage
    case model2dPosition
    case model2dBearing
    case model2dClickable
}

enum MarkerState {
    case undefined
    case invisible
    case visibleIcon
    case visibleLabel
    case visibleIconLabel

    var isVisible: Bool {
        !(self == .invisible)
    }

    var isIconVisible: Bool {
        self == .visibleIcon || self == .visibleIconLabel
    }

    var isLabelVisible: Bool {
        self == .visibleLabel || self == .visibleIconLabel
    }
}

enum Model2DState {
    case undefined
    case invisible
    case visible

    var isVisible: Bool {
        !(self == .invisible || self == .undefined)
    }
}

enum Constants {
    static let kMetersPerPixel = 0.014  // at 44°
}

enum PolygonState {
    case undefined
    case invisible
    case visible

    var isVisible: Bool {
        self == .visible
    }
}

/**
 This class is responsible for hosting map features (markers, polygons, etc.) and compare against a view model.
 If the "on-map" state of a feature differs from that of the view model, we compute a set of operations required to make the two states equal.
 */
actor ViewState {
    private weak var map: GMSMapView?
    let id: String

    var lastTimeTag = CFAbsoluteTimeGetCurrent()

    // This is a dictionary because state operations are idempotent so we only ever need to execute one
    /// One closure per changed characteristic, run on the main actor by `applyDelta()`. Main-actor isolated
    /// closures replace the main-queue sync each one used to open with: the hop is made once per view state,
    /// with `MainActor.run`, instead of once per operation from inside actor-isolated code.
    private nonisolated let deltaOperations = LockedObject<[StateOperation: @MainActor @Sendable (GMSMapView?) -> Void]>(value: [:])

    /// The characteristics the next `applyDelta()` will change, as `computeDelta` and `setMarkerState` recorded
    /// them. Read by the tests, which otherwise could not tell what a view model caused.
    nonisolated var pendingOperations: Set<StateOperation> { Set(deltaOperations.value.keys) }

    /// The operations recorded at least once since the view state was created, or since it came back into view.
    /// A property's first value is recorded even when it equals the property's default: the map object's own
    /// default may differ (a `GMSMarker` is tappable until told otherwise).
    private var recordedOnce = Set<StateOperation>()

    /// Makes `operation` pending, if the value behind it changed or it was never recorded. A render where
    /// nothing changed records nothing, and `applyDelta()` then has no reason to go to the main actor
    /// (SPEX-2946). A pending operation stays pending until `applyDelta()` has run it, so a render that is
    /// cancelled between computing and applying loses nothing.
    private func record(_ operation: StateOperation, changed: Bool, _ body: @escaping @MainActor @Sendable (GMSMapView?) -> Void) {
        guard changed || recordedOnce.contains(operation) == false else { return }
        recordedOnce.insert(operation)
        deltaOperations.value[operation] = body
    }

    nonisolated let marker = LockedObject<GMSMarker?>(value: nil)
    private nonisolated let polygons = LockedObject<[GMSPolygon]>(value: [])
    private nonisolated let polygonStrokes = LockedObject<[GMSPolygon]>(value: [])
    // Last applied geometry keeps both overlays reusable without reading their paths.
    private nonisolated let appliedPolygons = LockedObject<[PolygonRings: PolygonOverlayPair]>(value: [:])
    private nonisolated let floorPlanPolygons = LockedObject<[GMSPolygon]>(value: [])
    private nonisolated let overlay2D = LockedObject<GMSGroundOverlay?>(value: nil)
    private nonisolated let infoWindowAnchorPoint = LockedObject<CGPoint?>(value: nil)

    /// Rendered overlays inspected by the adapter tests.
    @MainActor var modelOverlay: GMSGroundOverlay? { overlay2D.value }
    nonisolated var polygonOverlays: [GMSPolygon] { polygons.value }
    nonisolated var floorPlanOverlays: [GMSPolygon] { floorPlanPolygons.value }
    nonisolated var polygonStrokeOverlays: [GMSPolygon] { polygonStrokes.value }
    /// The 2D model's ground overlay, read-only. For tests.
    nonisolated var model2DOverlay: GMSGroundOverlay? { overlay2D.value }

    private var is2dModelsEnabled = false

    private var isFloorPlanEnabled = false

    nonisolated let shouldShowInfoWindowShadow = LockedObject<Bool>(value: false)
    var shouldShowInfoWindow: Bool = false {
        didSet {
            shouldShowInfoWindowShadow.value = shouldShowInfoWindow
            // An open info window is asserted on every render: the map closes it by itself when the user taps
            // elsewhere or the marker leaves the map, and nothing here hears of that.
            record(.infoWindow, changed: oldValue != shouldShowInfoWindow || shouldShowInfoWindow) { [weak self] map in
                if self?.shouldShowInfoWindowShadow.value ?? false, map?.selectedMarker != self?.marker.value {
                    map?.selectedMarker = self?.marker.value
                    if let anchor = self?.infoWindowAnchorPoint.value {
                        self?.marker.value?.infoWindowAnchor = anchor
                    }
                }
                if self?.shouldShowInfoWindowShadow.value ?? false == false {
                    if let selected = map?.selectedMarker {
                        if selected == self?.marker.value {
                            map?.selectedMarker = nil
                        }
                    }
                }
            }
        }
    }

    // Area of the underlying MapsIndoors Geometry (not necessarily related to the rendered geometry)
    nonisolated let poiArea = LockedObject<Double>(value: 0.0)

    private var imageBundle: IconLabelBundle?
    private var model2dBundle: Model2DBundle?

    // Enables forced rendering (for selection & highlight) - collision logic checks this flag
    nonisolated let forceRender = LockedObject<Bool>(value: false)

    nonisolated let infoWindowText = LockedObject<String?>(value: nil)

    // MARK: Marker

    func setMarkerState(state: MarkerState) {
        markerState = state
    }

    nonisolated let markerStateShadow = LockedObject<MarkerState>(value: .undefined)
    var markerState: MarkerState = .undefined {
        didSet {
            markerStateShadow.value = markerState
            guard oldValue != markerState || recordedOnce.contains(.markerVisibility) == false else { return }
            switch markerState {
            case .visibleIconLabel:
                markerIcon = imageBundle?.both
            case .visibleIcon:
                markerIcon = imageBundle?.icon
            case .visibleLabel:
                markerIcon = imageBundle?.label
            case .undefined, .invisible:
                break
            }
            // The image just changed, so the anchor has to follow it: the overlap engine drops an icon or a label
            // through `setMarkerState`, and the anchor of the wider image would shift what is left (SPEX-2944).
            updateMarkerAnchor()

            record(.markerVisibility, changed: true) { [weak self] map in
                switch self?.markerStateShadow.value {
                case .visibleIconLabel, .visibleIcon, .visibleLabel:
                    self?.marker.value?.map = map
                case .undefined, .invisible:
                    self?.marker.value?.map = nil
                case .none:
                    return
                }
            }
        }
    }

    /// The `markerIconPlacement` of the latest view model with an image bundle. Kept so the anchor can be worked
    /// out again when the marker state changes between two view models.
    private var iconPlacement: String?

    /// The ground anchor of the image a marker in `state` shows: a point of the icon while the icon is shown,
    /// the label's centre for a label alone. Nil when the state shows no image, or there is no image to anchor.
    private func anchor(for state: MarkerState) -> CGPoint? {
        guard let bundle = imageBundle, bundle.getSize(state: .visibleIconLabel) != nil else { return nil }
        return switch state {
        case .visibleIconLabel: bundle.iconAnchor(placement: iconPlacement)
        case .visibleIcon: IconLabelBundle.fraction(forIconPlacement: iconPlacement)
        case .visibleLabel: CGPoint(x: 0.5, y: 0.5)
        case .undefined, .invisible: nil
        }
    }

    /// The info window anchor of the image a marker in `state` shows: the top of the image, above the icon while
    /// the icon and the label both show, above the middle of an icon or a label alone. Nil when `anchor(for:)` is.
    private func infoWindowAnchor(for state: MarkerState) -> CGPoint? {
        guard let bundle = imageBundle, anchor(for: state) != nil else { return nil }
        return state == .visibleIconLabel ? CGPoint(x: bundle.iconAnchor(placement: nil).x, y: 0) : CGPoint(x: 0.5, y: 0)
    }

    /// Sets the ground anchor and the info window anchor for the current marker state, image bundle and icon
    /// placement. Called when any of them changes. A state with no image keeps the anchors it had. The two are set
    /// together: an info window anchor left on the icon-and-label image would point beside a selected marker the
    /// overlap engine took the icon or the label from.
    private func updateMarkerAnchor() {
        guard let anchor = anchor(for: markerState) else { return }
        let infoWindowAnchor = infoWindowAnchor(for: markerState)
        infoWindowAnchorMoved = infoWindowAnchor != infoWindowAnchorPoint.value
        infoWindowAnchorPoint.value = infoWindowAnchor
        markerAnchor = anchor
        infoWindowAnchorMoved = false
    }

    /// Whether `updateMarkerAnchor()` is setting another info window anchor, so `markerAnchor` records its operation
    /// although the ground anchor stays.
    private var infoWindowAnchorMoved = false

    nonisolated let markerAnchorShadow = LockedObject<CGPoint>(value: CGPoint(x: 0.5, y: 0.5))
    var markerAnchor: CGPoint = CGPoint(x: 0.5, y: 0.5) {
        didSet {
            markerAnchorShadow.value = markerAnchor
            // Recorded when either anchor moved: the info window anchor can change with the image while the ground
            // anchor stays.
            record(.markerAnchor, changed: oldValue != markerAnchor || infoWindowAnchorMoved) { [weak self] _ in
                guard let self, let marker = self.marker.value else { return }
                if marker.groundAnchor != self.markerAnchorShadow.value {
                    marker.groundAnchor = self.markerAnchorShadow.value
                }
                if let infoWindowAnchor = self.infoWindowAnchorPoint.value, marker.infoWindowAnchor != infoWindowAnchor {
                    marker.infoWindowAnchor = infoWindowAnchor
                }
            }
        }
    }

    nonisolated let markerPositionShadow = LockedObject<CLLocationCoordinate2D?>(value: nil)
    var markerPosition: CLLocationCoordinate2D? {
        didSet {
            markerPositionShadow.value = markerPosition
            record(.markerPosition, changed: oldValue != markerPosition) { [weak self] _ in
                guard let markerPosition = self?.markerPositionShadow.value, self?.marker.value?.position != markerPosition else { return }
                self?.marker.value?.position = markerPosition
            }
        }
    }

    nonisolated let markerIconShadow = LockedObject<UIImage?>(value: nil)
    var markerIcon: UIImage? {
        didSet {
            markerIconShadow.value = markerIcon
            record(.markerIcon, changed: oldValue !== markerIcon) { [weak self] _ in
                guard self?.marker.value?.icon != self?.markerIconShadow.value, self?.markerIconShadow.value != nil else { return }
                self?.marker.value?.icon = self?.markerIconShadow.value
            }
        }
    }

    nonisolated let markerClickableShadow = LockedObject<Bool>(value: false)
    var markerClickable: Bool = false {
        didSet {
            markerClickableShadow.value = markerClickable
            record(.markerClickable, changed: oldValue != markerClickable) { [weak self] _ in
                self?.marker.value?.isTappable = self?.markerClickableShadow.value ?? false
            }
        }
    }

    // MARK: floorPlan
    nonisolated let floorPlanStateShadow = LockedObject<PolygonState>(value: .undefined)
    var floorPlanState: PolygonState = .undefined {
        didSet {
            floorPlanStateShadow.value = floorPlanState
            record(.floorplanVisibility, changed: oldValue != floorPlanState) { [weak self] map in
                switch self?.floorPlanStateShadow.value {
                case .visible:
                    for wall in self?.floorPlanPolygons.value ?? [] {
                        wall.map = map
                    }
                case .undefined, .invisible:
                    for wall in self?.floorPlanPolygons.value ?? [] {
                        wall.map = nil
                    }
                case .none:
                    return
                }
            }
        }
    }

    nonisolated let floorPlanStrokeColorShadow = LockedObject<UIColor?>(value: nil)
    var floorPlanStrokeColor: UIColor? {
        didSet {
            floorPlanStrokeColorShadow.value = floorPlanStrokeColor
            record(.floorplanStrokeColor, changed: oldValue != floorPlanStrokeColor) { [weak self] _ in
                for floorPlan in self?.floorPlanPolygons.value ?? [] {
                    floorPlan.strokeColor = self?.floorPlanStrokeColorShadow.value
                }
            }
        }
    }

    nonisolated let floorPlanStrokeWidthShadow = LockedObject<Double?>(value: nil)
    var floorPlanStrokeWidth: Double? {
        didSet {
            floorPlanStrokeWidthShadow.value = floorPlanStrokeWidth
            record(.floorplanStrokeWidth, changed: oldValue != floorPlanStrokeWidth) { [weak self] _ in
                for floorPlan in self?.floorPlanPolygons.value ?? [] {
                    floorPlan.strokeWidth = CGFloat(self?.floorPlanStrokeWidthShadow.value ?? 0.0)
                }
            }
        }
    }

    nonisolated let floorPlanFillColorShadow = LockedObject<UIColor?>(value: nil)
    var floorPlanFillColor: UIColor? {
        didSet {
            floorPlanFillColorShadow.value = floorPlanFillColor
            record(.floorplanFillColor, changed: oldValue != floorPlanFillColor) { [weak self] _ in
                for floorPlan in self?.floorPlanPolygons.value ?? [] {
                    floorPlan.fillColor = self?.floorPlanFillColorShadow.value
                }
            }
        }
    }

    nonisolated let floorPlanGeometriesShadow = LockedObject<[PolygonRings]>(value: [])
    var floorPlanGeometries: [PolygonRings]? {
        didSet {
            floorPlanGeometriesShadow.value = floorPlanGeometries ?? []
            record(.floorplanGeometry, changed: oldValue != floorPlanGeometries) { [weak self] map in
                let upper = Double(MapOverlayZIndex.endFloorPlanRange.rawValue)
                let lower = Double(MapOverlayZIndex.startFloorPlanRange.rawValue)
                let zindex = (abs(upper - (self?.poiArea.value ?? 0.0)).truncatingRemainder(dividingBy: lower) + lower) - 1  // -1 to ensure it is rendered below regular polygon geometry

                guard let floorPlanGeometries = self?.floorPlanGeometriesShadow.value, zindex.isFinite, zindex.isNaN == false else { return }
                for geometry in floorPlanGeometries {
                    if self?.floorPlanPolygons.value.contains(where: { geometry.matches($0) }) ?? true { continue }

                    let floorPlanPolygon = geometry.makePolygon()

                    // To avoid having the polygon briefly with its default blue color, before our logic updates it (causes flashing) - we set a transparent color here
                    floorPlanPolygon.fillColor = self?.floorPlanFillColorShadow.value ?? .red.withAlphaComponent(0.0)
                    floorPlanPolygon.strokeColor = self?.floorPlanStrokeColorShadow.value ?? .red.withAlphaComponent(0.0)
                    floorPlanPolygon.strokeWidth = self?.floorPlanStrokeWidthShadow.value ?? 0.0
                    floorPlanPolygon.zIndex = Int32(Int(zindex))
                    self?.floorPlanPolygons.value.append(floorPlanPolygon)

                    // In order for the updated geometry to be reflected, we need to remove/re-add the map
                    if self?.floorPlanStateShadow.value.isVisible ?? false {
                        floorPlanPolygon.map = map
                    }
                }
            }
        }
    }

    // MARK: Polygon
    nonisolated let polygonStateShadow = LockedObject<PolygonState>(value: .undefined)
    var polygonState: PolygonState = .undefined {
        didSet {
            polygonStateShadow.value = polygonState
            record(.polygonVisibility, changed: oldValue != polygonState) { [weak self] map in
                for polygon in self?.polygons.value ?? [] {
                    polygon.userData = self?.id
                }
                switch self?.polygonStateShadow.value {
                case .visible:
                    for polygon in (self?.polygons.value ?? []) + (self?.polygonStrokes.value ?? []) {
                        polygon.map = map
                    }
                case .undefined, .invisible:
                    for polygon in (self?.polygons.value ?? []) + (self?.polygonStrokes.value ?? []) {
                        polygon.map = nil
                    }
                case .none:
                    return
                }
            }
        }
    }

    nonisolated let polygonFillColorShadow = LockedObject<UIColor?>(value: nil)
    var polygonFillColor: UIColor? {
        didSet {
            polygonFillColorShadow.value = polygonFillColor
            record(.polygonFillColor, changed: oldValue != polygonFillColor) { [weak self] _ in
                for polygon in self?.polygons.value ?? [] {
                    polygon.fillColor = self?.polygonFillColorShadow.value
                }
            }
        }
    }

    nonisolated let polygonStrokeColorShadow = LockedObject<UIColor?>(value: nil)
    var polygonStrokeColor: UIColor? {
        didSet {
            polygonStrokeColorShadow.value = polygonStrokeColor
            record(.polygonStrokeColor, changed: oldValue != polygonStrokeColor) { [weak self] _ in
                for polygon in self?.polygonStrokes.value ?? [] {
                    polygon.strokeColor = self?.polygonStrokeColorShadow.value
                }
            }
        }
    }

    nonisolated let polygonStrokeWidthShadow = LockedObject<Double?>(value: nil)
    var polygonStrokeWidth: Double? {
        didSet {
            polygonStrokeWidthShadow.value = polygonStrokeWidth
            record(.polygonStrokeWidth, changed: oldValue != polygonStrokeWidth) { [weak self] _ in
                for polygon in self?.polygonStrokes.value ?? [] {
                    polygon.strokeWidth = CGFloat(self?.polygonStrokeWidthShadow.value ?? 0.0)
                }
            }
        }
    }

    private var polygonZIndex: Int32?
    nonisolated let polygonGeometriesShadow = LockedObject<[PolygonRings]>(value: [])
    var polygonGeometries: [PolygonRings]? {
        didSet {
            polygonGeometriesShadow.value = polygonGeometries ?? []
            let zIndex = MapOverlayZIndex.polygonZIndex(area: polygonAreaShadow.value)
            let zIndexChanged = polygonZIndex != zIndex
            polygonZIndex = zIndex
            record(.polygonGeometry, changed: oldValue != polygonGeometries || zIndexChanged) { [weak self] map in
                // The polygon's own area, not the marker's sort key: a polygon whose marker is hidden had none, and
                // was drawn over every other area (SPEX-3073).
                let zindex = MapOverlayZIndex.polygonZIndex(area: self?.polygonAreaShadow.value)

                guard let self else { return }
                let geometries = self.polygonGeometriesShadow.value
                var previous = self.appliedPolygons.value
                var applied: [PolygonRings: PolygonOverlayPair] = [:]
                var fills: [GMSPolygon] = []
                var strokes: [GMSPolygon] = []
                for geometry in geometries {
                    guard applied[geometry] == nil else { continue }
                    let pair: PolygonOverlayPair
                    if let existing = previous.removeValue(forKey: geometry) {
                        pair = existing
                    } else {
                        let polygon = geometry.makePolygon()
                        polygon.fillColor = self.polygonFillColorShadow.value ?? .clear
                        polygon.strokeWidth = 0
                        polygon.userData = self.id
                        polygon.isTappable = self.polygonClickableShadow.value

                        // Strokes sit above every area fill, without intercepting taps inside rooms.
                        let stroke = geometry.makePolygon()
                        stroke.fillColor = .clear
                        stroke.strokeColor = self.polygonStrokeColorShadow.value ?? .clear
                        stroke.strokeWidth = self.polygonStrokeWidthShadow.value ?? 0
                        stroke.zIndex = Int32(MapOverlayZIndex.polygonStroke.rawValue)
                        stroke.isTappable = false
                        pair = PolygonOverlayPair(fill: polygon, stroke: stroke)

                        if self.polygonStateShadow.value.isVisible {
                            polygon.map = map
                            stroke.map = map
                        }
                    }
                    pair.fill.zIndex = zindex
                    applied[geometry] = pair
                    fills.append(pair.fill)
                    strokes.append(pair.stroke)
                }
                for pair in previous.values {
                    pair.fill.map = nil
                    pair.stroke.map = nil
                }
                self.appliedPolygons.value = applied
                self.polygons.value = fills
                self.polygonStrokes.value = strokes
            }
        }
    }

    /// The area polygon's `.polygonArea`, which orders it among the other area polygons.
    nonisolated let polygonAreaShadow = LockedObject<Double?>(value: nil)

    nonisolated let polygonClickableShadow = LockedObject<Bool>(value: false)
    var polygonClickable: Bool = false {
        didSet {
            polygonClickableShadow.value = polygonClickable
            record(.polygonClickable, changed: oldValue != polygonClickable) { [weak self] _ in
                for polygon in self?.polygons.value ?? [] {
                    polygon.isTappable = self?.polygonClickableShadow.value ?? false
                }
            }
        }
    }

    // MARK: 2D Model

    private nonisolated let model2DStateShadow = LockedObject<Model2DState>(value: .undefined)
    private var model2DState: Model2DState = .undefined {
        didSet {
            model2DStateShadow.value = model2DState
            record(.model2dVisibility, changed: oldValue != model2DState) { [weak self] map in
                switch self?.model2DStateShadow.value {
                case .visible:
                    self?.overlay2D.value?.map = map
                case .undefined, .invisible:
                    self?.overlay2D.value?.map = nil
                case .none:
                    return
                }
            }
        }
    }

    private nonisolated let model2DPositionShadow = LockedObject<CLLocationCoordinate2D?>(value: nil)
    private var model2DPosition: CLLocationCoordinate2D? {
        didSet {
            model2DPositionShadow.value = model2DPosition
            record(.model2dPosition, changed: oldValue != model2DPosition) { [weak self] _ in
                guard let model2DPosition = self?.model2DPositionShadow.value, self?.overlay2D.value?.position != model2DPosition else { return }
                self?.overlay2D.value?.position = model2DPosition
            }
        }
    }

    private nonisolated let model2DImageShadow = LockedObject<UIImage?>(value: nil)
    private var model2DImage: UIImage? {
        didSet {
            model2DImageShadow.value = model2DImage
            // Always recorded on assignment: the operation also sets the bounds, from the position and the size
            // in metres. `computeDelta` assigns only when the image, its scale or its size in metres changed.
            record(.model2dImage, changed: true) { [weak self] _ in
                // The bounds give the overlay its size: built out from the model's point, then the position, the
                // overlay's anchor in the middle of the bounds, is put back on that point. The position operation
                // is recorded only when the point moves, so without this a new image (another zoom's scale) left
                // the model half its size off to the north-east (SPEX-2946).
                var bounds: GMSCoordinateBounds?
                let point = self?.model2DPositionShadow.value
                if let point {
                    let east = GMSGeometryOffset(point, self?.model2DWidthMeters.value ?? 0, 90)
                    let northEast = GMSGeometryOffset(east, self?.model2DHeightMeters.value ?? 0, 0)
                    bounds = GMSCoordinateBounds(coordinate: point, coordinate: northEast)
                }

                self?.overlay2D.value?.bounds = bounds
                if let point {
                    self?.overlay2D.value?.position = point
                }
                self?.overlay2D.value?.icon = self?.model2DImageShadow.value

                let upper = Double(MapOverlayZIndex.endModel2DRange.rawValue)
                let lower = Double(MapOverlayZIndex.startModel2DRange.rawValue)
                let zindex = abs(upper - (self?.poiArea.value ?? 0.0)).truncatingRemainder(dividingBy: lower) + lower
                self?.overlay2D.value?.zIndex = Int32(zindex)
            }
        }
    }

    private nonisolated let model2DBearingShadow = LockedObject<Double?>(value: nil)
    private var model2DBearing: Double? {
        didSet {
            model2DBearingShadow.value = model2DBearing
            record(.model2dBearing, changed: oldValue != model2DBearing) { [weak self] _ in
                self?.overlay2D.value?.bearing = self?.model2DBearingShadow.value ?? 0.0
            }
        }
    }

    private nonisolated let model2DClickableShadow = LockedObject<Bool>(value: false)
    var model2DClickable: Bool = false {
        didSet {
            model2DClickableShadow.value = model2DClickable
            record(.model2dClickable, changed: oldValue != model2DClickable) { [weak self] _ in
                self?.overlay2D.value?.isTappable = self?.model2DClickableShadow.value ?? false
            }
        }
    }

    var iconSize = CGSize.zero
    var labelSize = CGSize.zero

    @MainActor
    var bounds: CGRect? {
        get async {
            guard let mapView = await map, await markerState.isVisible, let markerPos = await markerPosition, await markerIcon != nil else { return nil }
            var rect: CGRect?

            let p = mapView.projection.point(for: markerPos)
            if let size = await imageBundle?.getSize(state: markerState) {
                let x = await p.x - (size.width * markerAnchor.x)
                let y = await p.y - (size.height * markerAnchor.y)
                rect = CGRect(x: x.rounded(.down), y: y.rounded(.down), width: size.width.rounded(.down), height: size.height.rounded(.down))
            }

            return rect
        }
    }

    private nonisolated let model2DWidthMeters = LockedObject<Double>(value: 0.0)
    private nonisolated let model2DHeightMeters = LockedObject<Double>(value: 0.0)

    private var latestModel: (any MPViewModel)?

    /// What the current `model2DImage` was scaled from.
    private var model2DSource: Model2DSource?

    /// What the current `imageBundle` was drawn from.
    private var imageBundleInputs: IconLabelBundleInputs?

    /// Image roles ("marker icon", "2D model") for which a malformed asset has
    /// already been logged, so a persistently-bad backend image is reported once
    /// rather than every render. Cleared when the asset becomes valid or is
    /// removed, so a later re-download is reported again if it too is malformed.
    private var loggedMalformedImageRoles = Set<String>()

    @MainActor
    init(viewModel: any MPViewModel, map: GMSMapView, is2dModelEnabled: Bool, isFloorPlanEnabled: Bool) async {
        id = viewModel.id
        self.map = map
        self.latestModel = viewModel

        marker.value = GMSMarker(position: CLLocationCoordinate2D(latitude: 0, longitude: 0))
        // Clusters stay below selected and highlighted locations, including icon-only markers.
        let clusterOffset = viewModel.id.hasPrefix("MPCluster+") ? -1 : 0
        marker.value?.zIndex = Int32(MapOverlayZIndex.startMarkerOverlay.rawValue + clusterOffset)
        overlay2D.value = GMSGroundOverlay(bounds: nil, icon: nil)
        polygons.value = [GMSPolygon]()

        is2dModelsEnabled = is2dModelEnabled
        self.isFloorPlanEnabled = isFloorPlanEnabled

        marker.value?.userData = id
        overlay2D.value?.userData = id
    }

    /// False from the moment the view state left the view until a view model brings it back. Leaving the view
    /// releases the images once, not on every render the view state stays cached for.
    private var isInView = true

    /// If the view state is no longer in view, it may still be cached - but we remove the marker icon, to ease the memory load on the Maps SDK
    ///
    /// The marker is taken off the map with its icon: a marker on the map with no icon shows Google's red pin.
    /// The 2D model stays where it is, with no image. This runs on the map here, and not as pending operations,
    /// because the renderer applies those only for the view states in view, and the general icon operation
    /// never applies a nil icon (SPEX-2945). The next `computeDelta` puts both back.
    func setMarkedAsNoLongerInView() async {
        guard isInView else { return }
        isInView = false
        self.markerIcon = nil
        self.model2DImage = nil
        model2DSource = nil
        let marker = marker
        let overlay2D = overlay2D
        await MainActor.run {
            marker.value?.map = nil
            marker.value?.icon = nil
            overlay2D.value?.icon = nil
        }
    }

    /// Computes the set of state operations required to have the view state's properties reflect those in the view model.
    /// This is done by assigning model values to the view state's corresponding property. Upon each property assignment, it check
    /// whether the value has changed - and a function is created to accommodate this change property and reflect the changes on corresponding map feature.
    func computeDelta(newModel: any MPViewModel, cameraZoom: Double) {
        lastTimeTag = CFAbsoluteTimeGetCurrent()
        if isInView == false {
            // Back in view: the marker is off the map and the images are gone, so everything is recorded again.
            recordedOnce.removeAll()
            isInView = true
        }

        // Skip malformed backend images instead of letting one bad asset break the
        // render: a marker icon / 2D-model image that decoded to a degenerate size
        // (or has no rasterizable backing) is dropped by `markerState` / `model2DState`
        // below via `isValidForMapRendering`, so the rest of this feature and every
        // other feature still renders. Report each dropped asset once here.
        logIfImageMalformed(role: "marker icon", malformed: newModel.iconImageValidity.malformedImage, id: newModel.id)
        if is2dModelsEnabled {
            logIfImageMalformed(role: "2D model", malformed: newModel.model2DImageValidity.malformedImage, id: newModel.id)
        }

        infoWindowText.value = newModel.marker?.properties[.markerLabelInfoWindow] as? String
        markerState = newModel.markerState

        computeMarkerState(newModel: newModel)

        shouldShowInfoWindow = newModel.showInfoWindow

        polygonState = newModel.polygonState
        if polygonState.isVisible || polygonState == .undefined {
            if let fillColor = newModel.polygonFillColor {
                polygonFillColor = fillColor
            }
            if let strokeColor = newModel.polygonStrokeColor {
                polygonStrokeColor = strokeColor
            }
            if let strokeWidth = newModel.polygonStrokeWidth {
                polygonStrokeWidth = strokeWidth
            }
            polygonAreaShadow.value = newModel.polygon?.properties[.polygonArea] as? Double
            polygonGeometries = newModel.polygonGeometries
            polygonClickable = newModel.polygon?.properties[.clickable] as? Bool ?? false
        }

        if isFloorPlanEnabled {
            floorPlanState = newModel.floorPlanState
            if floorPlanState.isVisible || floorPlanState == .undefined {
                floorPlanStrokeColor = newModel.floorPlanStrokeColor
                floorPlanStrokeWidth = newModel.floorPlanStrokeWidth
                floorPlanFillColor = newModel.floorPlanFillColor
                floorPlanGeometries = newModel.floorPlanGeometries
            }
        }

        if is2dModelsEnabled {
            model2DState = newModel.model2DState
            if model2DState.isVisible || model2DState == .undefined {
                if let bundle = newModel.model2DBundle {
                    if map != nil, let image = bundle.icon {
                        // The zoom is read on the main actor once per render (`Renderer.stage0`) and handed in,
                        // rather than read off the main-thread camera from this actor.
                        let zoom = Int(cameraZoom)
                        let scaleFactor =
                            switch zoom {
                            case 21: 1.0
                            case 20: 0.9
                            case 19: 0.6
                            case 18: 0.4
                            case 17: 0.2
                            default:
                                0.1
                            }

                        // Scaling makes a new image every time, so it is done only when what it is made from
                        // changed. The size in metres is part of that: the image operation sets the bounds.
                        let source = Model2DSource(image: image, scaleFactor: scaleFactor, widthMeters: bundle.widthMeters, heightMeters: bundle.heightMeters)
                        if source != model2DSource || model2DImage == nil {
                            let newMaxDimension = max(image.size.width, image.size.height) * CGFloat(scaleFactor)
                            model2DImage = image.downSize(to: newMaxDimension)
                            model2DSource = source
                        }
                    }

                    model2dBundle = bundle
                    model2DWidthMeters.value = bundle.widthMeters
                    model2DHeightMeters.value = bundle.heightMeters
                }

                if let position = newModel.model2DPosition {
                    model2DPosition = position
                }

                if let bearing = newModel.model2DBearing {
                    model2DBearing = bearing
                }

                model2DClickable = newModel.model2D?.properties[.clickable] as? Bool ?? false
            }
        }
    }

    /// Logs (once per role) that a present-but-malformed image is being skipped.
    /// A `nil` or valid image clears the role so a later malformed re-download is
    /// reported again.
    private func logIfImageMalformed(role: String, malformed: UIImage?, id: String) {
        guard let malformed else {
            loggedMalformedImageRoles.remove(role)
            return
        }
        guard loggedMalformedImageRoles.insert(role).inserted else { return }
        MPLog.google.error("Skipping malformed \(role) image for location \(id) (size \(malformed.size)); other map content is unaffected.")
    }

    private func computeMarkerState(newModel: any MPViewModel) {
        if markerState.isVisible || markerState == .undefined {
            // Drawing the label and the icon-and-label image makes new images every time, so it is done only when
            // what they are drawn from changed. The same images then mean the same marker icon (SPEX-2946).
            let inputs = newModel.iconLabelBundleInputs
            let bundle: IconLabelBundle?
            if inputs == imageBundleInputs, let imageBundle {
                bundle = imageBundle
            } else {
                bundle = newModel.iconLabelBundle
                imageBundleInputs = bundle == nil ? nil : inputs
            }
            if let bundle {
                if let image = bundle.both {
                    markerIcon = image
                }
                imageBundle = bundle
                iconSize = bundle.iconSize
                labelSize = bundle.labelSize
                markerClickable = newModel.marker?.properties[.clickable] as? Bool ?? false

                if newModel.marker?.properties[.isCollidable] as? Bool ?? true == false {
                    forceRender.value = true
                } else {
                    forceRender.value = false
                }

                // The state was set before this bundle and placement were known, so the anchor is worked out again
                // here. It is a point of the icon, wherever the label put the icon in the image (SPEX-2943).
                // The info window anchor is worked out with it, at the top of the image (SPEX-2944).
                iconPlacement = newModel.marker?.properties[.markerIconPlacement] as? String
                updateMarkerAnchor()
            }
            markerPosition = newModel.markerPosition
            if let area = newModel.marker?.properties[.markerGeometryArea] {
                poiArea.value = area as? Double ?? 0.0
            }
        }
    }

    /// Executes the set of state operations, computed to "catch up" with the state of the latest view model
    func applyDelta() async {
        let renderOperationsInOrder: [StateOperation] = [
            .markerAnchor,
            .markerIcon,
            .markerVisibility,
            .markerPosition,
            .markerClickable,
            .infoWindow,
            .polygonStrokeWidth,
            .polygonFillColor,
            .polygonStrokeColor,
            .polygonVisibility,
            .polygonGeometry,
            .polygonClickable,
            .floorplanStrokeWidth,
            .floorplanStrokeColor,
            .floorplanVisibility,
            .floorplanGeometry,
            .model2dImage,
            .model2dBearing,
            .model2dVisibility,
            .model2dPosition,
            .model2dClickable,
        ]

        // Taken, not copied: what runs below is no longer pending. Anything recorded while it runs stays.
        let pending = deltaOperations.value
        deltaOperations.value.removeAll()
        let operations = renderOperationsInOrder.compactMap { pending[$0] }
        guard operations.isEmpty == false else { return }
        let map = self.map
        // One hop per view state, and the actor suspends for it instead of blocking its thread on a main-queue
        // sync per operation, as it used to.
        await MainActor.run {
            for operation in operations {
                operation(map)
            }
        }
    }

    /// Removes all map features from the mapview
    @MainActor
    func destroy() async {
        marker.value?.icon = nil
        marker.value?.map = nil
        overlay2D.value?.icon = nil
        overlay2D.value?.map = nil
        for polygon in polygons.value + polygonStrokes.value {
            polygon.map = nil
        }
        for polygon in floorPlanPolygons.value {
            polygon.map = nil
        }
        deltaOperations.value.removeAll()
    }
}

/// What a view state's 2D model image is made from: the source image by identity, the zoom's scale factor, and
/// the size in metres its bounds come from.
struct Model2DSource: Equatable {
    let image: UIImage
    let scaleFactor: Double
    let widthMeters: Double
    let heightMeters: Double

    static func == (lhs: Model2DSource, rhs: Model2DSource) -> Bool {
        lhs.image === rhs.image && lhs.scaleFactor == rhs.scaleFactor && lhs.widthMeters == rhs.widthMeters && lhs.heightMeters == rhs.heightMeters
    }
}

/// Everything `MPViewModel.iconLabelBundle` draws from: the icon by identity, the label's text and style, and
/// the side the label goes on. Two view models with equal inputs give the same images.
struct IconLabelBundleInputs: Equatable {
    let icon: UIImage?
    let label: String?
    let labelAnchor: String?
    let labelStyle: [String]

    static func == (lhs: IconLabelBundleInputs, rhs: IconLabelBundleInputs) -> Bool {
        lhs.icon === rhs.icon && lhs.label == rhs.label && lhs.labelAnchor == rhs.labelAnchor && lhs.labelStyle == rhs.labelStyle
    }
}

final class Model2DBundle: Sendable {
    let icon: UIImage?

    let widthMeters: Double
    let heightMeters: Double

    required init(icon: UIImage?, widthMeters: Double, heightMeters: Double) {
        self.icon = icon
        self.widthMeters = widthMeters
        self.heightMeters = heightMeters
    }
}

private struct PolygonOverlayPair {
    let fill: GMSPolygon
    let stroke: GMSPolygon
}

/// One polygon of a feature's geometry, as Google Maps draws it: its outline and the holes cut out of it.
///
/// A GeoJSON polygon is a list of rings, the first its outline and the rest its holes. Each polygon of a
/// `Polygon` or `MultiPolygon` feature becomes one of these, so a hole is cut out of its polygon rather than drawn
/// as a filled polygon of its own (SPEX-3031).
struct PolygonRings: Hashable {
    /// The same rings: the same outline and the same holes, in order, by encoded path.
    static func == (lhs: PolygonRings, rhs: PolygonRings) -> Bool { lhs.encoded == rhs.encoded }

    func hash(into hasher: inout Hasher) { hasher.combine(encoded) }

    let outer: GMSPath
    let holes: [GMSPath]
    /// The outline then the holes, encoded once for comparison and overlay lookup.
    private let encoded: [String]

    /// The polygons of a `Polygon` or `MultiPolygon` geometry, one per polygon. Empty for any other geometry, and
    /// for the coordinate types `MPViewModelFeatureGeometry` accepts but the producer never writes (`MPPolygonGeometry`,
    /// `[[[MPPoint]]]`, `MPMultiPolygonGeometry`), as before.
    static func rings(of geometry: MPViewModelFeatureGeometry?) -> [PolygonRings] {
        switch geometry?.coordinates {
        case let rings as [[MPPoint]] where geometry?.type == .Polygon:
            [PolygonRings(rings)].compactMap { $0 }
        case let polygons as [MPPolygonGeometry] where geometry?.type == .MultiPolygon:
            polygons.compactMap { PolygonRings($0.coordinates) }
        default:
            []
        }
    }

    /// `nil` for a polygon with no rings.
    init?(_ rings: [[MPPoint]]) {
        let paths = rings.map { ring in
            let path = GMSMutablePath()
            for point in ring {
                path.add(point.coordinate)
            }
            return path
        }
        guard let outer = paths.first else { return nil }
        self.outer = outer
        holes = Array(paths.dropFirst())
        encoded = paths.map { $0.encodedPath() }
    }

    func makePolygon() -> GMSPolygon {
        let polygon = GMSPolygon(path: outer)
        polygon.holes = holes.isEmpty ? nil : holes
        return polygon
    }

    /// Whether `polygon` already draws these rings: the same outline and the same holes, in order.
    func matches(_ polygon: GMSPolygon) -> Bool {
        let drawn = [polygon.path].compactMap { $0 } + (polygon.holes ?? [])
        return drawn.count == encoded.count && zip(drawn, encoded).allSatisfy { $0.encodedPath() == $1 }
    }
}

final class IconLabelBundle: Sendable {
    let icon: UIImage?
    let label: UIImage?
    let iconSize: CGSize
    let labelSize: CGSize
    let both: UIImage?
    /// Where the icon is drawn inside `both`. With no label, `both` is the icon and this is its whole area.
    let iconFrame: CGRect

    required init(icon: UIImage?, label: UIImage?, labelPosition: MPLabelPosition = .right) {
        self.icon = icon
        self.label = label
        iconSize = icon?.size ?? CGSize.zero
        labelSize = label?.size ?? CGSize.zero
        both = Self.compile(icon: icon, label: label, position: labelPosition)
        if let icon, let label {
            iconFrame = Self.layout(icon: icon.size, label: label.size, position: labelPosition).icon
        } else {
            iconFrame = CGRect(origin: .zero, size: iconSize)
        }
    }

    /// The ground anchor of the icon-and-label image: the point of the icon that `placement` names, as a fraction
    /// of the image. The centre of the image when there is no icon or no image to measure.
    func iconAnchor(placement: String?) -> CGPoint {
        guard icon != nil, let size = both?.size, size.width > 0, size.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let fraction = Self.fraction(forIconPlacement: placement)
        return CGPoint(
            x: (iconFrame.minX + fraction.x * iconFrame.width) / size.width,
            y: (iconFrame.minY + fraction.y * iconFrame.height) / size.height)
    }

    /// The point of an icon that a `markerIconPlacement` names, as a fraction of the icon. Its centre for
    /// "center", no placement, or one that is not known.
    static func fraction(forIconPlacement placement: String?) -> CGPoint {
        switch placement {
        case "bottom": CGPoint(x: 0.5, y: 1.0)
        case "top": CGPoint(x: 0.5, y: 0.0)
        case "left": CGPoint(x: 0.0, y: 0.5)
        case "right": CGPoint(x: 1.0, y: 0.5)
        default: CGPoint(x: 0.5, y: 0.5)
        }
    }

    /// Where the icon and the label go in the image that holds both, and the size of that image. `compile` draws
    /// from it and `iconFrame` is read from it, so the anchor cannot disagree with the drawing.
    private static func layout(icon: CGSize, label: CGSize, position: MPLabelPosition) -> (size: CGSize, icon: CGRect, label: CGRect) {
        let respectDistance = CGFloat(3)
        let size: CGSize
        let iconOrigin: CGPoint
        let labelOrigin: CGPoint
        switch position {
        case .top, .bottom:
            size = CGSize(width: max(icon.width, label.width), height: icon.height + label.height + respectDistance)
            let iconX = (size.width - icon.width) / 2
            let labelX = (size.width - label.width) / 2
            if position == .top {
                iconOrigin = CGPoint(x: iconX, y: label.height + respectDistance)
                labelOrigin = CGPoint(x: labelX, y: 0)
            } else {
                iconOrigin = CGPoint(x: iconX, y: 0)
                labelOrigin = CGPoint(x: labelX, y: icon.height + respectDistance)
            }
        case .left, .right:
            size = CGSize(width: icon.width + label.width + respectDistance, height: max(icon.height, label.height))
            let iconY = (size.height - icon.height) / 2
            let labelY = (size.height - label.height) / 2
            if position == .left {
                iconOrigin = CGPoint(x: label.width + respectDistance, y: iconY)
                labelOrigin = CGPoint(x: 0, y: labelY)
            } else {
                iconOrigin = CGPoint(x: 0, y: iconY)
                labelOrigin = CGPoint(x: icon.width + respectDistance, y: labelY)
            }
        }
        return (size, CGRect(origin: iconOrigin, size: icon), CGRect(origin: labelOrigin, size: label))
    }

    func getSize(state: MarkerState) -> CGSize? {
        switch state {
        case .invisible:
            nil
        case .visibleIcon:
            iconSize
        case .visibleLabel:
            labelSize
        case .visibleIconLabel:
            both?.size
        default:
            nil
        }
    }

    private static func compile(icon: UIImage?, label: UIImage?, position: MPLabelPosition) -> UIImage? {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false  // true = no alpha channel, for debugging

        // Early return if neither are set
        guard let icon, let label else {
            return icon ?? label
        }

        let layout = layout(icon: icon.size, label: label.size, position: position)
        guard layout.size != .zero else { return nil }

        let renderer = UIGraphicsImageRenderer(size: layout.size, format: format)
        return renderer.image { _ in
            icon.draw(at: layout.icon.origin)
            label.draw(at: layout.label.origin)
        }
    }
}

/// A marker/2D-model source image classified for both rendering and diagnostics,
/// so the `data[...] as? UIImage` cast and validity check happen in one place.
private enum ImageValidity {
    /// No image supplied.
    case absent
    /// A renderable image.
    case valid(UIImage)
    /// A present-but-unrenderable asset (degenerate size or no rasterizable backing).
    case malformed(UIImage)

    init(_ image: UIImage?) {
        switch image {
        case .none: self = .absent
        case .some(let image): self = image.isValidForMapRendering ? .valid(image) : .malformed(image)
        }
    }

    /// The image to render, or `nil` when absent or malformed — malformed assets are
    /// skipped so one bad image never aborts/corrupts the render.
    var renderable: UIImage? {
        if case .valid(let image) = self { return image }
        return nil
    }

    /// The offending image when one is present but unrenderable, else `nil`.
    var malformedImage: UIImage? {
        if case .malformed(let image) = self { return image }
        return nil
    }
}

/// Convenience extensions for view models, useful in the ViewState class' logic
extension MPViewModel {
    var markerState: MarkerState {
        if let feature = marker {
            let hasLabel = feature.properties[.markerLabel] != nil
            let hasIcon = validIconImage != nil
            if hasIcon, hasLabel {
                return .visibleIconLabel
            }
            if hasIcon {
                return .visibleIcon
            }
            if hasLabel {
                return .visibleLabel
            }
        }
        return .invisible
    }

    var markerPosition: CLLocationCoordinate2D? {
        if let point = marker?.geometry.coordinates as? MPPoint {
            return point.coordinate
        }
        return nil
    }

    var polygonState: PolygonState {
        if let feature = polygon {
            let hasGeometry = polygonGeometries.isEmpty == false
            let hasArea = feature.properties[.polygonArea] as? Double != nil
            if hasGeometry, hasArea {
                return .visible
            } else {
                return .invisible
            }
        }
        return .invisible
    }

    var polygonGeometries: [PolygonRings] {
        PolygonRings.rings(of: polygon?.geometry)
    }

    var floorPlanState: PolygonState {
        let hasfloorPlan = floorPlanGeometries.isEmpty == false
        if hasfloorPlan {
            return .visible
        } else {
            return .invisible
        }
    }

    /// Empty for a floor plan produced outside its zoom range: Google has no zoom filter, so it draws only one in range.
    var floorPlanGeometries: [PolygonRings] {
        guard floorPlanExtrusion?.properties[.floorPlanInRange] as? Bool != false else { return [] }
        return PolygonRings.rings(of: floorPlanExtrusion?.geometry)
    }

    var floorPlanFillColor: UIColor? {
        if let colorHex = floorPlanExtrusion?.properties[.floorPlanFillColorAlpha] as? String {
            return UIColor(hex: colorHex)
        }
        return nil
    }

    var floorPlanStrokeColor: UIColor? {
        if let colorHex = floorPlanExtrusion?.properties[.floorPlanStrokeColorAlpha] as? String {
            return UIColor(hex: colorHex)
        }
        return nil
    }

    var floorPlanStrokeWidth: Double? {
        floorPlanExtrusion?.properties[.floorPlanStrokeWidth] as? Double
    }

    var polygonFillColor: UIColor? {
        if let colorHex = polygon?.properties[.polygonFillcolorAlpha] as? String {
            return UIColor(hex: colorHex)
        }
        return nil
    }

    var polygonStrokeColor: UIColor? {
        if let colorHex = polygon?.properties[.polygonStrokeColorAlpha] as? String {
            return UIColor(hex: colorHex)
        }
        return nil
    }

    var polygonStrokeWidth: Double? {
        polygon?.properties[.polygonStrokeWidth] as? Double
    }

    var iconLabelBundle: IconLabelBundle? {
        let labelImage = computedLabelImage
        let iconImage = validIconImage

        var labelPosition: MPLabelPosition = .right

        if let position = marker?.properties[.labelAnchor] as? String {
            labelPosition =
                switch position {
                case "left":
                    .right
                case "top":
                    .bottom
                case "bottom":
                    .top
                default:
                    .left
                }
        }

        return IconLabelBundle(icon: iconImage, label: labelImage, labelPosition: labelPosition)
    }

    /// What `iconLabelBundle` draws from. Keep in step with `iconLabelBundle` and `computedLabelImage`: a property
    /// read there and missing here would leave a stale image on the map.
    var iconLabelBundleInputs: IconLabelBundleInputs {
        let properties = marker?.properties
        let styleKeys: [MPModelPropertyKey] = [.labelSize, .labelFont, .labelColor, .labelOpacity, .labelHaloWidth, .labelHaloColor, .labelHaloBlur, .labelMaxWidth]
        return IconLabelBundleInputs(
            icon: validIconImage,
            label: properties?[.markerLabel] as? String,
            labelAnchor: properties?[.labelAnchor] as? String,
            labelStyle: styleKeys.map { key in properties?[key].map { String(describing: $0) } ?? "" })
    }

    // MARK: 2D Model

    var model2DBundle: Model2DBundle? {
        Model2DBundle(
            icon: computedImage,
            widthMeters: (model2D?.properties[.model2DWidth] as? Double) ?? 0,
            heightMeters: (model2D?.properties[.model2DHeight] as? Double) ?? 0)
    }

    var model2DState: Model2DState {
        validModel2DImage != nil ? .visible : .invisible
    }

    /// The marker icon source image classified for rendering and diagnostics.
    fileprivate var iconImageValidity: ImageValidity { ImageValidity(data[.icon] as? UIImage) }

    /// The 2D-model source image classified for rendering and diagnostics.
    fileprivate var model2DImageValidity: ImageValidity { ImageValidity(data[.model2D] as? UIImage) }

    /// The marker icon to render, or `nil` when absent or malformed. A backend asset
    /// that decoded to an unrenderable image is treated as "no icon" so it is skipped
    /// rather than aborting/corrupting the render (see ``UIImage/isValidForMapRendering``).
    var validIconImage: UIImage? { iconImageValidity.renderable }

    /// The 2D-model image to render, or `nil` when absent or malformed. See ``validIconImage``.
    var validModel2DImage: UIImage? { model2DImageValidity.renderable }

    var model2DPosition: CLLocationCoordinate2D? {
        if let point = model2D?.geometry.coordinates as? MPPoint {
            return point.coordinate
        }
        return nil
    }

    var model2DBearing: Double? {
        if let bearing = model2D?.properties[.model2dBearing] as? Double {
            return Double(bearing)
        }
        return nil
    }

    // for 2D Model
    var computedImage: UIImage? {
        switch model2DState {
        case .undefined, .invisible:
            return nil
        case .visible:
            return validModel2DImage
        }
    }

    private var computedLabelImage: UIImage? {
        let format = UIGraphicsImageRendererFormat.preferred()
        let opacity = marker?.properties[.labelOpacity] as? Bool
        format.opaque = opacity ?? false

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        paragraphStyle.lineBreakMode = .byWordWrapping

        var attrs: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraphStyle]

        guard let string = (marker?.properties[.markerLabel] as? String),
            let fontSize = marker?.properties[.labelSize] as? Int,
            let fontName = marker?.properties[.labelFont] as? String,
            let fontColor = marker?.properties[.labelColor] as? String,
            let fontOpacity = marker?.properties[.labelOpacity] as? Double,
            let haloWidth = marker?.properties[.labelHaloWidth] as? Int,
            let haloColor = marker?.properties[.labelHaloColor] as? String,
            let haloBlur = marker?.properties[.labelHaloBlur] as? Int
        else { return nil }

        attrs[.font] = UIFont(name: fontName, size: CGFloat(fontSize))
        attrs[.foregroundColor] = UIColor(hex: fontColor)?.withAlphaComponent(CGFloat(fontOpacity))
        attrs[.strokeColor] = UIColor(hex: haloColor)?.withAlphaComponent(1)
        attrs[.strokeWidth] = -haloWidth
        let shadow = NSShadow()
        shadow.shadowBlurRadius = CGFloat(haloBlur)
        shadow.shadowOffset = .zero
        shadow.shadowColor = UIColor(hex: haloColor)?.withAlphaComponent(1)
        attrs[.shadow] = shadow

        let size = labelSplitAndSizing(string: string, width: Double(marker?.properties[.labelMaxWidth] as? UInt ?? UInt.max), att: attrs)
        guard size != .zero else { return nil }
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            string.draw(with: CGRect(origin: .zero, size: CGSize(width: size.width, height: size.height)), options: .usesLineFragmentOrigin, attributes: attrs, context: nil)
        }
    }

    func labelSplitAndSizing(string: String, width: Double, att: [NSAttributedString.Key: Any]) -> CGSize {
        NSString(string: string).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: NSStringDrawingOptions.usesLineFragmentOrigin,
            attributes: att,
            context: nil
        ).size
    }
}

extension UIImage {
    /// Whether this image can be safely scaled and handed to Google Maps.
    ///
    /// A backend asset that decoded to a degenerate size (zero, negative, NaN or
    /// infinite) or that has no rasterizable backing store cannot be drawn by
    /// `UIGraphicsImageRenderer` nor rendered by Google Maps — feeding it into the
    /// render pipeline can abort or corrupt the whole frame. Images that fail this
    /// check are skipped so a single bad asset never takes the rest of the map down
    /// with it.
    ///
    /// A `CIImage`-backed image is deliberately accepted: SDK marker/2D assets are
    /// backend-decoded (so `CGImage`-backed), but a caller could still supply a
    /// valid `CIImage`-only icon. Rejecting it would drop a good icon (a visible
    /// regression) to guard against the rare case where it fails to draw — being
    /// inclusive is the safer trade-off.
    var isValidForMapRendering: Bool {
        let width = size.width
        let height = size.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return false }
        return cgImage != nil || ciImage != nil
    }
}

// MARK: Temporarily here

/// The different positions to place label of an MPLocation on the map.
@objc enum MPLabelPosition: Int, Codable {
    /// Will place labels on top.
    case top

    /// Will place labels on bottom.
    case bottom

    /// Will place labels on left.
    case left

    /// Will place labels on right.
    case right
}

/// A lock-guarded box, so a `ViewState` actor can expose a field to the main actor (the delta closures) and
/// to the `OverlapEngine` actor without an `await`.
///
/// SAFETY: the reference itself is only ever read or written under the lock, which is what `Sendable` promises
/// here. It says nothing about the boxed value: most boxes hold Google Maps objects (`GMSMarker`, `GMSPolygon`,
/// `GMSGroundOverlay`, `PolygonRings` around `GMSPath`s), which are main-thread objects, and every site that touches
/// one of those *through* the box does so on the main actor (the delta closures) or only compares / reads a scalar
/// off it (`OverlapEngine`). The scalar and image boxes (`Bool`, `Double`, `CGPoint`, `UIImage?`, enums) are values.
/// A new box holding a mutable non-UI reference would need its own argument before joining this list.
final class LockedObject<T>: @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<T>

    required init(value: T) {
        storage = OSAllocatedUnfairLock(uncheckedState: value)
    }

    var value: T {
        get { storage.withLockUnchecked { $0 } }
        set { storage.withLockUnchecked { $0 = newValue } }
    }
}
