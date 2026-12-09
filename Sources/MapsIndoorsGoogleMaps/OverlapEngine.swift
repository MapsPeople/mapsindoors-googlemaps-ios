import Foundation
import GameplayKit
@preconcurrency import GoogleMaps
@_spi(Private) import MapsIndoorsCore
import os

actor OverlapEngine {
    private let intersectionThreshold = 0.15  // percent

    private var views = [ViewState]()
    private var projection: GMSProjection? = nil

    private let tree = OSAllocatedUnfairLock<GKQuadtree<Entry>?>(uncheckedState: nil)
    private var entries = [String: Entry]()

    init() {}

    private func buildTree(viewStates: [ViewState]) async {
        tree.withLockUnchecked { tree in
            tree = GKQuadtree(boundingQuad: GKQuad(quadMin: vector_float2(-10_000, -10_000), quadMax: vector_float2(10_000, 10_000)), minimumCellSize: 18)
        }

        for view in viewStates {
            guard let projection else { continue }
            let viewEntry = await Entry(viewState: view, projection: projection)
            entries[view.id] = viewEntry
            await addEntry(entry: viewEntry)
        }
    }

    /// Run collision checks for each view state, against all other view states - and handle potential collisions by computing delta operations
    func computeDeltas(views: [ViewState], projection: GMSProjection, overlapPolicy: MPCollisionHandling) async throws {
        guard overlapPolicy != .allowOverLap else { return }

        self.views = views.sorted(by: { a, b in a.id < b.id })
        self.projection = projection

        self.entries.removeAll(keepingCapacity: true)

        await buildTree(viewStates: views)

        for view in views {
            try Task.checkCancellation()
            if let current = self.entries[view.id], let bounds = await current.viewState.bounds {
                for hit in entries(in: bounds) {
                    try Task.checkCancellation()
                    guard hit.id != current.id else { continue }
                    let (winner, loser) = self.decideCollision(a: current, b: hit)
                    await self.resolveCollision(winnerEntry: winner, loserEntry: loser, overlapPolicy: overlapPolicy)
                }
            }
        }
    }

    /// Returns a (winner, loser)-tuple.
    /// The winner is determined by the smallest geometry size (poiArea). In case they are equal - we use the lat/lng to determine a winner.
    /// The most northern or the most eastern point wins.
    /// If a viewstate is "selected", it should always be the winner!
    private func decideCollision(a: Entry, b: Entry) -> (Entry, Entry) {
        if a.viewState.forceRender.value == true { return (a, b) }
        if b.viewState.forceRender.value == true { return (b, a) }

        // 1. Compare based on poiArea size
        if a.viewState.poiArea.value != b.viewState.poiArea.value {
            return a.viewState.poiArea.value < b.viewState.poiArea.value ? (a, b) : (b, a)
        }

        // 2. Compare based on id - alphabetically
        if a.viewState.poiArea.value == b.viewState.poiArea.value {
            let aName = a.viewState.id
            let bName = b.viewState.id
            if aName != bName {
                return aName < bName ? (a, b) : (b, a)
            }
        }

        return (a, b)
    }

    /// Decide what delta operations should be commited to view states in order to resolve the collision according to the set MPCollisionHandling.
    /// Here we know that a collision has happened between two entries (and their underlying view states), so we remove them from the rtree -
    /// make the necessary state mutations to resolve the conflict - and re-add them to the rtree (in order to update their hitbox representation).
    private func resolveCollision(winnerEntry: Entry, loserEntry: Entry, overlapPolicy: MPCollisionHandling) async {
        guard let winner = winnerEntry.viewState, let loser = loserEntry.viewState else { return }
        guard !(winner.forceRender.value == true && loser.forceRender.value == true) else { return }

        await removeEntry(entry: winnerEntry)
        await removeEntry(entry: loserEntry)

        // Give the loser a chance to keep its remaining component before measuring the remaining overlap.
        switch overlapPolicy {
        case .removeIconFirst where await loser.markerState.isLabelVisible:
            await loser.setMarkerState(state: .visibleLabel)
        case .removeLabelFirst where await loser.markerState.isIconVisible:
            await loser.setMarkerState(state: .visibleIcon)
        default:
            break
        }

        if let winnerBounds = await winner.bounds, let loserBounds = await loser.bounds,
            winnerBounds.intersects(with: loserBounds, byAtLeast: intersectionThreshold)
        {
            await loser.setMarkerState(state: .invisible)
        }

        await addEntry(entry: winnerEntry)
        await addEntry(entry: loserEntry)
    }

    func addEntry(entry: Entry) async {
        if let bounds = await entry.viewState.bounds {
            // Add hit detection points for all four corners, edges and center
            tree.withLockUnchecked { tree in
                // Four corners
                let _1 = tree?.add(entry, at: bounds.gkBoundingBoxMin)
                let _2 = tree?.add(entry, at: bounds.gkBoundingBoxMax)
                let _3 = tree?.add(entry, at: vector_float2(bounds.gkBoundingBoxMax.x, bounds.gkBoundingBoxMin.y))
                let _4 = tree?.add(entry, at: vector_float2(bounds.gkBoundingBoxMin.x, bounds.gkBoundingBoxMax.y))

                // Center
                let _5 = tree?.add(entry, at: vector_float2(bounds.gkBoundingBoxMax.x - bounds.gkBoundingBoxMin.x, bounds.gkBoundingBoxMax.y - bounds.gkBoundingBoxMin.y))

                // Four edge center points
                let _6 = tree?.add(entry, at: vector_float2(bounds.gkBoundingBoxMin.x + ((bounds.gkBoundingBoxMax.x - bounds.gkBoundingBoxMin.x) / 2), bounds.gkBoundingBoxMin.y))
                let _7 = tree?.add(entry, at: vector_float2(bounds.gkBoundingBoxMin.x + ((bounds.gkBoundingBoxMax.x - bounds.gkBoundingBoxMin.x) / 2), bounds.gkBoundingBoxMax.y))
                let _8 = tree?.add(entry, at: vector_float2(bounds.gkBoundingBoxMin.x, bounds.gkBoundingBoxMin.y + ((bounds.gkBoundingBoxMax.y - bounds.gkBoundingBoxMin.y) / 2)))
                let _9 = tree?.add(entry, at: vector_float2(bounds.gkBoundingBoxMax.x, bounds.gkBoundingBoxMin.y + ((bounds.gkBoundingBoxMax.y - bounds.gkBoundingBoxMin.y) / 2)))

                entry.nodes.append(contentsOf: [_1, _2, _3, _4, _5, _6, _7, _8, _9].compactMap { $0 })
            }
        }
    }

    /// The entries with a hit point inside `bounds`: the view states a marker with these bounds may collide with.
    func entries(in bounds: CGRect) -> [Entry] {
        tree.withLockUnchecked { tree in
            tree?.elements(in: GKQuad(quadMin: bounds.gkBoundingBoxMin, quadMax: bounds.gkBoundingBoxMax)) ?? []
        }
    }

    func removeEntry(entry: Entry) async {
        tree.withLockUnchecked { tree in
            for node in entry.nodes {
                tree?.remove(entry, using: node)
            }
        }
    }
}

extension CGRect {
    var gkBoundingBoxMin: SIMD2<Float> {
        return SIMD2<Float>(Float(minX), Float(minY))
    }

    var gkBoundingBoxMax: SIMD2<Float> {
        return SIMD2<Float>(Float(maxX), Float(maxY))
    }
}

class Entry: NSObject {
    weak var viewState: ViewState!
    let id: String
    weak var projection: GMSProjection!

    var nodes = [GKQuadtreeNode]()

    required init(viewState: ViewState, projection: GMSProjection) async {
        self.viewState = viewState
        self.projection = projection
        id = viewState.id
    }
}

/// AI generated
extension CGRect {
    /// Checks if the current CGRect intersects with another CGRect by at least a specified percentage.
    ///
    /// - Parameters:
    ///   - rect2: The other CGRect to check for intersection.
    ///   - threshold: A value between 0.0 and 1.0 (inclusive) representing the minimum percentage of overlap required.
    ///                For example, 0.2 means at least 20% overlap is needed to return true.
    /// - Returns: `true` if the intersection area is at least the specified percentage of either of the two rectangles,
    ///            otherwise `false`.
    public func intersects(with rect2: CGRect, byAtLeast threshold: CGFloat) -> Bool {
        guard threshold >= 0.0 && threshold <= 1.0 else {
            print("Warning: Intersection threshold should be between 0.0 and 1.0. Returning false.")
            return false
        }

        let intersection = self.intersection(rect2)

        // If there is no intersection, return false immediately.
        guard !intersection.isNull else {
            return false
        }

        let selfArea = self.width * self.height
        let otherArea = rect2.width * rect2.height
        let intersectionArea = intersection.width * intersection.height

        // Check if the intersection area is at least the threshold percentage of either rectangle's area.
        return (intersectionArea / selfArea >= threshold) || (intersectionArea / otherArea >= threshold)
    }
}
