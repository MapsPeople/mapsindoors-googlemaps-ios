//
//  GMControlsView.swift
//  MapsIndoorsGoogleMaps
//
//  Created by Aditya Singh Gaharwar on 01/12/2026.
//  Copyright © 2026 MapsPeople A/S. All rights reserved.
//

import GoogleMaps
import UIKit

/// The view inside a `GMSMapView` that the SDK's controls (the floor selector) go in, kept reachable by assistive
/// technology.
///
/// While its `accessibilityElementsHidden` is `true`, Google's default, a `GMSMapView` hides everything inside it
/// from VoiceOver, Full Keyboard Access, Voice Control and Switch Control, the SDK's controls with the rest. Unhiding
/// it alone would also expose Google's markers, which have no names. So while the host leaves the map's elements
/// hidden, the map lists this view and nothing else. A host that unhides them, to reach Google's markers, keeps
/// Google's own list, which reaches this view as one of the map view's subviews.
///
/// The host's choice is the map view's `accessibilityElementsHidden` as the host last set it, directly or through
/// ``GoogleMapProvider/mpAccessibilityElementsHidden``, before the provider was made or after.
///
/// The view covers the map view and takes its layout margins, so the controls lay themselves out against the map's
/// bounds, safe area and margins as they did in the map view itself, and lets every touch that misses a control
/// through to the map. It is made with the provider, before the views added to the map after it, so it comes to the
/// front when a control is added to it: the controls are drawn above those views, as they were in the map view.
@MainActor
final class GMControlsView: UIView {
    private weak var mapView: GMSMapView?
    private var observation: NSKeyValueObservation?
    /// Set while this view writes the map view's flag, so its own writes are not taken for the host's.
    private var isApplying = false

    /// Whether the host keeps the map's own elements hidden from assistive technology: Google's default, until the
    /// host sets it.
    private(set) var hostHidesMapElements = true

    /// The controls view in `mapView`: the one an earlier provider added, or a new one.
    static func installed(in mapView: GMSMapView) -> GMControlsView {
        if let existing = mapView.subviews.lazy.compactMap({ $0 as? GMControlsView }).first {
            return existing
        }
        let view = GMControlsView(mapView: mapView)
        mapView.addSubview(view)
        return view
    }

    private init(mapView: GMSMapView) {
        self.mapView = mapView
        super.init(frame: mapView.bounds)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Exactly the map view's margins: none of its own, so the map's are the larger on every side.
        layoutMargins = .zero
        insetsLayoutMarginsFromSafeArea = false
        preservesSuperviewLayoutMargins = true
        backgroundColor = .clear
        hostHidesMapElements = mapView.accessibilityElementsHidden
        observation = mapView.observe(\.accessibilityElementsHidden, options: [.new]) { [weak self] _, change in
            guard let hidden = change.newValue else { return }
            guard Thread.isMainThread else {
                // GCD-NECESSARY: a host setting the flag off the main thread is followed a moment later.
                DispatchQueue.main.async { self?.hostSet(hidden: hidden) }
                return
            }
            MainActor.assumeIsolated { self?.hostSet(hidden: hidden) }
        }
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        superview?.bringSubviewToFront(self)
    }

    /// A touch that misses every control goes to the map.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    /// The host's choice through ``GoogleMapProvider/mpAccessibilityElementsHidden``.
    func setHostHidesMapElements(_ hidden: Bool) {
        hostSet(hidden: hidden)
    }

    private func hostSet(hidden: Bool) {
        guard !isApplying else { return }
        hostHidesMapElements = hidden
        apply()
    }

    private func apply() {
        guard let mapView else { return }
        let current = mapView.accessibilityElements
        let listsThisView = current?.count == 1 && (current?.first as AnyObject?) === self

        isApplying = true
        defer { isApplying = false }
        if current != nil, !listsThisView {
            // A list the host gave the map view is the host's to keep, and the host's choice goes to the map as is.
            mapView.accessibilityElementsHidden = hostHidesMapElements
        } else if hostHidesMapElements {
            mapView.accessibilityElementsHidden = false
            mapView.accessibilityElements = [self]
        } else {
            mapView.accessibilityElementsHidden = false
            if listsThisView { mapView.accessibilityElements = nil }
        }
    }
}
