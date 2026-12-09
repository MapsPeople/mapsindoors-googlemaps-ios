import Foundation
@preconcurrency import GoogleMaps
@_spi(Private) import MapsIndoorsCore

actor Renderer {
    private weak var map: GMSMapView?

    init(map: GMSMapView?) {
        self.map = map
    }

    var is2dModelsEnabled = false
    var isFloorPlanEnabled = false

    func setIsModel2DEnabled(_ value: Bool) {
        is2dModelsEnabled = value
    }

    func setIsFloorPlanEnabled(_ value: Bool) {
        isFloorPlanEnabled = value
    }

    // Keeping track of active view states (things in view)
    private var views = [String: ViewState]()

    /// Test instrumentation: the model ids of the view states this renderer currently keeps. Read-only, so
    /// `GoogleMapProviderConcurrencyTests` can prove its renders really create and destroy view states.
    var liveViewStateIds: Set<String> { Set(views.keys) }

    /// Test instrumentation: the view state kept for a model id, in view or cached. Read-only.
    func viewState(for id: String) -> ViewState? { views[id] }

    private let overlapEngine = OverlapEngine()

    // Renders are serialized one layer up, in `GoogleMapProvider.setViewModels`,
    // which cancels the in-flight render before chaining the next so the newest
    // intent supersedes stale ones. A semaphore here would serialize too but
    // could only queue renders FIFO — it can't cancel a superseded render — so
    // it is intentionally not used.

    /// Test instrumentation: the peak number of `setViewModels` bodies running
    /// concurrently on this reentrant actor. The provider serializes renders, so
    /// this must never exceed 1 — `GoogleMapProviderConcurrencyTests` asserts on
    /// it to prove the serialization barrier holds under concurrent callers.
    private(set) var peakConcurrentRenders = 0
    private var activeRenders = 0

    func setViewModels(models: [any MPViewModel], collision: MPCollisionHandling, forceClear: Bool) async throws {
        activeRenders += 1
        peakConcurrentRenders = max(peakConcurrentRenders, activeRenders)
        defer { activeRenders -= 1 }

        try Task.checkCancellation()

        let ids = models.map(\.id)
        let newSet = Set<String>(ids)
        let oldSet = Set<String>(views.keys)
        let noLongerInView = oldSet.subtracting(newSet)

        if let projection = await stage0AcquireProjection()?.projection {
            try Task.checkCancellation()

            let cameraZoom = await stage0AcquireCameraZoom()

            await stage1PurgeViewStates(noLongerInView: noLongerInView, forceClear: forceClear)

            try Task.checkCancellation()

            try await stage2ComputeDeltas(models: models, cameraZoom: cameraZoom)

            try Task.checkCancellation()

            let viewStatesInView = await computeViewStatesInView(ids: ids)

            try Task.checkCancellation()

            try await stage3OverlapDetection(collision: collision, projection: projection, inView: viewStatesInView)

            try Task.checkCancellation()

            try await stage4ApplyDeltas(inView: viewStatesInView)
        }
    }

    /// SAFETY: `GMSProjection` is the immutable snapshot Google Maps hands out for one camera state; the
    /// overlap engine only reads it (`point(for:)`, `visibleRegion()`), and it is never mutated by anyone.
    /// The box is what lets the main actor hand it to this actor without a per-site suppression.
    struct ProjectionSnapshot: @unchecked Sendable {
        let projection: GMSProjection
    }

    // Read the projection (requires main thread)
    @MainActor
    func stage0AcquireProjection() async -> ProjectionSnapshot? {
        guard let map = await map else { return nil }
        return ProjectionSnapshot(projection: map.projection)
    }

    // Read the camera zoom (requires main thread); `ViewState.computeDelta` sizes 2D models from it.
    @MainActor
    func stage0AcquireCameraZoom() async -> Double {
        await Double(map?.camera.zoom ?? 0)
    }

    // Clean up viewstates outside of the current view
    func stage1PurgeViewStates(noLongerInView: Set<String>, forceClear: Bool) async {
        let currentTime = CFAbsoluteTimeGetCurrent()
        for id in noLongerInView {
            // Kill the view state if either:
            // - The total number of active view states exceeds the limit,
            // - It has been >10 seconds since we last viewed the view state
            // - forceClear flag is true (likely due to a floor change)
            let timeLimitSec = 10.0
            let viewsLimit = 250
            let noOfActiveViewStates = views.count
            let timeSinceLastViewed = await currentTime - (views[id]?.lastTimeTag ?? 0)

            if timeSinceLastViewed > timeLimitSec || noOfActiveViewStates > viewsLimit || forceClear {
                if let view = views[id] {
                    await view.destroy()
                }
                views[id] = nil
            }

            // Let the view model know that it is not visualized required atm. It releases its images on the map
            // itself: stage 4 applies deltas only for the view states in view.
            if let view = views[id] {
                await view.setMarkedAsNoLongerInView()
            }
        }
    }

    // Compute which delta operations needs to be applied to each view state, to reflect the model's values
    func stage2ComputeDeltas(models: [any MPViewModel], cameraZoom: Double) async throws {
        guard let map else { return }

        for model in models {
            try Task.checkCancellation()
            // Compute delta between view state and view model, if one exists
            if let view = self.views[model.id] {
                await view.computeDelta(newModel: model, cameraZoom: cameraZoom)
            } else {
                // Otherwise, create view state
                let view = await self.initViewState(viewModel: model, map: map)
                await view.computeDelta(newModel: model, cameraZoom: cameraZoom)
                self.views[model.id] = view
            }
        }
    }

    func initViewState(viewModel: any MPViewModel, map: GMSMapView) async -> ViewState {
        await ViewState(viewModel: viewModel, map: map, is2dModelEnabled: is2dModelsEnabled, isFloorPlanEnabled: isFloorPlanEnabled)
    }

    // Compute which view state instances are in view after stage 2
    func computeViewStatesInView(ids: [String]) async -> [ViewState] {
        var viewStatesInView = [ViewState]()
        viewStatesInView.reserveCapacity(ids.count)
        for modelId in ids {
            if let viewState = views[modelId] {
                viewStatesInView.append(viewState)
            }
        }
        return viewStatesInView
    }

    // Perform overlap detection on all view states in view
    func stage3OverlapDetection(collision: MPCollisionHandling, projection: GMSProjection, inView: [ViewState]) async throws {
        guard collision != .allowOverLap else { return }
        try await self.overlapEngine.computeDeltas(views: inView, projection: projection, overlapPolicy: collision)
    }

    // Apply the previously computed delta to each view state in view
    func stage4ApplyDeltas(inView: [ViewState]) async throws {
        for viewState in inView {
            try Task.checkCancellation()
            await viewState.applyDelta()
        }
    }
}
