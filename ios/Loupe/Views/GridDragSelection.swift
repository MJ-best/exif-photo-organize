import CoreGraphics
import Foundation
import SwiftUI
import UIKit

/// Deterministic geometry for LOUPE's uniform 1:1 square photo grid.
/// Because every cell has an identical square frame, hit-testing during drag-to-select runs in
/// O(1) time with zero `PreferenceKey` layout thrashing — even on 20,000-photo libraries.
struct GridLayoutMetrics: Equatable, Sendable {
    let containerWidth: CGFloat
    let columnCount: Int
    let cellSize: CGFloat
    let spacing: CGFloat
    let padding: CGFloat

    init(
        containerWidth: CGFloat,
        minCellSize: CGFloat,
        spacing: CGFloat = 6,
        padding: CGFloat = 8
    ) {
        let safeWidth = max(1, containerWidth)
        let safeMinCell = max(1, minCellSize)
        let safeSpacing = max(0, spacing)
        let safePadding = max(0, padding)
        let available = max(1, safeWidth - safePadding * 2)
        let cols = max(1, Int(floor((available + safeSpacing) / (safeMinCell + safeSpacing))))
        let size = max(1, (available - safeSpacing * CGFloat(cols - 1)) / CGFloat(cols))

        self.containerWidth = safeWidth
        self.columnCount = cols
        self.cellSize = size
        self.spacing = safeSpacing
        self.padding = safePadding
    }

    var gridItems: [GridItem] {
        Array(
            repeating: GridItem(.fixed(cellSize), spacing: spacing, alignment: .center),
            count: columnCount
        )
    }

    /// Strict hit-test used to begin a drag or long-press selection.
    /// Returns `nil` when the touch begins outside populated cells (e.g. empty trailing slots).
    func strictIndex(at point: CGPoint, itemCount: Int) -> Int? {
        guard itemCount > 0 else { return nil }
        let localX = point.x - padding
        let localY = point.y - padding
        let stride = cellSize + spacing
        let gridWidth = CGFloat(columnCount) * cellSize + CGFloat(max(0, columnCount - 1)) * spacing
        guard localX >= 0, localX <= gridWidth, localY >= 0 else { return nil }

        let col = min(columnCount - 1, max(0, Int(floor(localX / stride))))
        let row = Int(floor(localY / stride))
        let index = row * columnCount + col
        guard index >= 0 && index < itemCount else { return nil }
        return index
    }

    /// Clamped hit-test used while a drag-selection gesture is actively moving across the grid.
    /// Clamps edge padding, inter-item gaps, and empty trailing space on the last row to the
    /// nearest valid cell — matching Apple Photos' continuous range selection feel.
    func clampedIndex(at point: CGPoint, itemCount: Int) -> Int? {
        guard itemCount > 0 else { return nil }
        let totalRows = (itemCount + columnCount - 1) / columnCount
        let stride = cellSize + spacing
        let localX = point.x - padding
        let localY = point.y - padding

        let rawCol = Int(floor((localX + spacing * 0.5) / stride))
        let rawRow = Int(floor((localY + spacing * 0.5) / stride))
        let col = max(0, min(columnCount - 1, rawCol))
        let row = max(0, min(totalRows - 1, rawRow))
        return max(0, min(itemCount - 1, row * columnCount + col))
    }
}

/// Pure range-selection state machine matching Apple Photos:
/// - Starting on an unselected cell selects the contiguous `[anchor...current]` range.
/// - Starting on an already selected cell deselects the contiguous `[anchor...current]` range.
/// - Reversing direction restores cells outside the current range to `baseSelection`.
/// - Selections made before the gesture began stay intact outside the dragged range.
struct DragSelectionSession: Equatable, Sendable {
    let anchorIndex: Int
    let shouldSelect: Bool
    let baseSelection: Set<Int64>
    private(set) var lastIndex: Int

    init(anchorIndex: Int, anchorID: Int64, baseSelection: Set<Int64>, forceSelect: Bool? = nil) {
        self.anchorIndex = anchorIndex
        self.shouldSelect = forceSelect ?? !baseSelection.contains(anchorID)
        self.baseSelection = baseSelection
        self.lastIndex = anchorIndex
    }

    mutating func selection(visibleIDs: [Int64], currentIndex: Int) -> Set<Int64>? {
        guard !visibleIDs.isEmpty else { return nil }
        let clampedAnchor = max(0, min(visibleIDs.count - 1, anchorIndex))
        let clampedCurrent = max(0, min(visibleIDs.count - 1, currentIndex))
        lastIndex = clampedCurrent

        let lower = min(clampedAnchor, clampedCurrent)
        let upper = max(clampedAnchor, clampedCurrent)
        var next = baseSelection
        if shouldSelect {
            for idx in lower...upper {
                next.insert(visibleIDs[idx])
            }
        } else {
            for idx in lower...upper {
                next.remove(visibleIDs[idx])
            }
        }
        return next
    }
}

/// Computes continuous edge auto-scroll velocity (pt/s) when dragging near the top or bottom of
/// the grid viewport.
enum AutoScrollSpeed {
    static func velocityPointsPerSecond(
        viewportY: CGFloat,
        visibleTop: CGFloat,
        visibleBottom: CGFloat,
        edgeZone: CGFloat = 72,
        minSpeed: CGFloat = 140,
        maxSpeed: CGFloat = 760
    ) -> CGFloat {
        guard edgeZone > 0, visibleBottom > visibleTop else { return 0 }
        let topLimit = visibleTop + edgeZone
        let bottomLimit = visibleBottom - edgeZone

        if viewportY < topLimit {
            let depth = min(1, max(0, (topLimit - viewportY) / edgeZone))
            return -(minSpeed + (maxSpeed - minSpeed) * depth * depth)
        }
        if viewportY > bottomLimit {
            let depth = min(1, max(0, (viewportY - bottomLimit) / edgeZone))
            return minSpeed + (maxSpeed - minSpeed) * depth * depth
        }
        return 0
    }
}

/// Bridges native UIKit gesture recognition (`UIPanGestureRecognizer` + `UILongPressGestureRecognizer`
/// + `CADisplayLink` edge auto-scroll) onto SwiftUI's backing `UIScrollView` so photographers can:
/// 1. Swipe horizontally in selection mode, then drag freely in any direction to range-select or
///    range-deselect photos while vertical swipes still scroll naturally (Apple Photos behavior).
/// 2. Long-press any photo (even outside selection mode) and keep dragging without lifting the
///    finger to enter selection mode and immediately sweep-select multiple photos.
struct GridDragSelectionOverlay: UIViewRepresentable {
    let metrics: GridLayoutMetrics
    let visibleIDs: [Int64]
    let selectedIDs: Set<Int64>
    let isSelectionMode: Bool
    let onEnterSelectionMode: () -> Void
    let onApplySelection: (Set<Int64>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> GridAnchorView {
        let view = GridAnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onHierarchyChanged = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: GridAnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.update(
            anchorView: uiView,
            metrics: metrics,
            visibleIDs: visibleIDs,
            selectedIDs: selectedIDs,
            isSelectionMode: isSelectionMode,
            onEnterSelectionMode: onEnterSelectionMode,
            onApplySelection: onApplySelection
        )
        coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: GridAnchorView, coordinator: Coordinator) {
        uiView.onHierarchyChanged = nil
        coordinator.detach()
    }

    final class GridAnchorView: UIView {
        var onHierarchyChanged: (@MainActor (GridAnchorView) -> Void)?

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            onHierarchyChanged?(self)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                onHierarchyChanged?(self)
                Task { @MainActor [weak self] in
                    guard let self, self.window != nil else { return }
                    self.onHierarchyChanged?(self)
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private enum ActiveGesture {
            case pan
            case longPress
        }

        private weak var anchorView: UIView?
        private weak var attachedScrollView: UIScrollView?

        private var metrics = GridLayoutMetrics(containerWidth: 320, minCellSize: 112)
        private var visibleIDs: [Int64] = []
        private var currentSelectedIDs: Set<Int64> = []
        private var isSelectionMode: Bool = false
        private var onEnterSelectionMode: (() -> Void)?
        private var onApplySelection: ((Set<Int64>) -> Void)?

        private lazy var dragSelectPan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.delegate = self
            pan.isEnabled = false
            return pan
        }()

        private lazy var longPressSelect: UILongPressGestureRecognizer = {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            press.minimumPressDuration = 0.32
            press.allowableMovement = 12
            press.cancelsTouchesInView = true
            press.delegate = self
            return press
        }()

        private var activeSession: DragSelectionSession?
        private var activeGesture: ActiveGesture?
        private var lastViewportPoint: CGPoint?
        private var displayLink: CADisplayLink?
        private var lastAutoScrollTimestamp: CFTimeInterval = 0

        func update(
            anchorView: UIView,
            metrics: GridLayoutMetrics,
            visibleIDs: [Int64],
            selectedIDs: Set<Int64>,
            isSelectionMode: Bool,
            onEnterSelectionMode: @escaping () -> Void,
            onApplySelection: @escaping (Set<Int64>) -> Void
        ) {
            self.anchorView = anchorView
            self.metrics = metrics
            if self.visibleIDs != visibleIDs && activeSession != nil {
                endActiveSession()
            }
            self.visibleIDs = visibleIDs
            self.currentSelectedIDs = selectedIDs
            self.isSelectionMode = isSelectionMode
            self.onEnterSelectionMode = onEnterSelectionMode
            self.onApplySelection = onApplySelection

            if activeSession == nil {
                dragSelectPan.isEnabled = isSelectionMode
            }
        }

        func attachIfNeeded(from view: UIView) {
            self.anchorView = view
            guard let scrollView = Self.findEnclosingScrollView(from: view) else { return }
            if attachedScrollView === scrollView { return }

            detach()
            attachedScrollView = scrollView
            scrollView.addGestureRecognizer(dragSelectPan)
            scrollView.addGestureRecognizer(longPressSelect)
            scrollView.panGestureRecognizer.require(toFail: dragSelectPan)
            dragSelectPan.isEnabled = isSelectionMode
        }

        func detach() {
            endActiveSession()
            if let scrollView = attachedScrollView {
                scrollView.removeGestureRecognizer(dragSelectPan)
                scrollView.removeGestureRecognizer(longPressSelect)
            }
            attachedScrollView = nil
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let anchorView, let scrollView = attachedScrollView, !visibleIDs.isEmpty else {
                return false
            }

            if gestureRecognizer === dragSelectPan {
                guard isSelectionMode, activeSession == nil else { return false }
                let velocity = dragSelectPan.velocity(in: scrollView)
                // Horizontal-dominant swipe initiates drag-select; vertical-dominant yields to scroll.
                guard abs(velocity.x) >= abs(velocity.y) * 0.75 else { return false }
                let currentPoint = dragSelectPan.location(in: anchorView)
                let startPoint = Self.panStartPoint(for: dragSelectPan, in: anchorView)
                return metrics.strictIndex(at: startPoint, itemCount: visibleIDs.count) != nil
                    || metrics.strictIndex(at: currentPoint, itemCount: visibleIDs.count) != nil
            }

            if gestureRecognizer === longPressSelect {
                guard activeSession == nil else { return false }
                let point = longPressSelect.location(in: anchorView)
                return metrics.strictIndex(at: point, itemCount: visibleIDs.count) != nil
            }

            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        // MARK: - Gesture Handlers

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let anchorView, let scrollView = attachedScrollView else { return }
            switch gesture.state {
            case .began:
                let currentPoint = gesture.location(in: anchorView)
                let startPoint = Self.panStartPoint(for: gesture, in: anchorView)
                guard let anchorIndex = metrics.strictIndex(at: startPoint, itemCount: visibleIDs.count)
                    ?? metrics.strictIndex(at: currentPoint, itemCount: visibleIDs.count) else {
                    gesture.isEnabled = false
                    gesture.isEnabled = isSelectionMode
                    return
                }
                startSession(at: anchorIndex, gestureKind: .pan, forceSelect: nil)
                updateSession(atGridPoint: currentPoint)
                updateViewportTracking(gesture: gesture, in: scrollView)

            case .changed:
                guard activeGesture == .pan else { return }
                let point = gesture.location(in: anchorView)
                updateSession(atGridPoint: point)
                updateViewportTracking(gesture: gesture, in: scrollView)

            case .ended, .cancelled, .failed:
                if activeGesture == .pan {
                    endActiveSession()
                }

            default:
                break
            }
        }

        private static func panStartPoint(for gesture: UIPanGestureRecognizer, in view: UIView) -> CGPoint {
            let current = gesture.location(in: view)
            let translation = gesture.translation(in: view)
            return CGPoint(x: current.x - translation.x, y: current.y - translation.y)
        }

        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard let anchorView, let scrollView = attachedScrollView else { return }
            switch gesture.state {
            case .began:
                let point = gesture.location(in: anchorView)
                guard let index = metrics.strictIndex(at: point, itemCount: visibleIDs.count) else { return }
                let wasSelectionMode = isSelectionMode
                if !wasSelectionMode {
                    onEnterSelectionMode?()
                    isSelectionMode = true
                }
                LoupeHaptics.impact()
                startSession(at: index, gestureKind: .longPress, forceSelect: wasSelectionMode ? nil : true)
                updateViewportTracking(gesture: gesture, in: scrollView)

            case .changed:
                guard activeGesture == .longPress else { return }
                let point = gesture.location(in: anchorView)
                updateSession(atGridPoint: point)
                updateViewportTracking(gesture: gesture, in: scrollView)

            case .ended, .cancelled, .failed:
                if activeGesture == .longPress {
                    endActiveSession()
                }

            default:
                break
            }
        }

        // MARK: - Selection Session & Auto-Scroll

        private func startSession(at index: Int, gestureKind: ActiveGesture, forceSelect: Bool?) {
            guard index >= 0 && index < visibleIDs.count else { return }
            LoupeHaptics.prepareSelection()
            var session = DragSelectionSession(
                anchorIndex: index,
                anchorID: visibleIDs[index],
                baseSelection: currentSelectedIDs,
                forceSelect: forceSelect
            )
            activeGesture = gestureKind
            if let updated = session.selection(visibleIDs: visibleIDs, currentIndex: index) {
                activeSession = session
                applyIfChanged(updated, haptic: gestureKind == .pan)
            }
        }

        private func updateSession(atGridPoint point: CGPoint) {
            guard var session = activeSession,
                  let nextIndex = metrics.clampedIndex(at: point, itemCount: visibleIDs.count) else {
                return
            }
            let indexChanged = nextIndex != session.lastIndex
            if let updated = session.selection(visibleIDs: visibleIDs, currentIndex: nextIndex) {
                activeSession = session
                applyIfChanged(updated, haptic: indexChanged)
            }
        }

        private func applyIfChanged(_ next: Set<Int64>, haptic: Bool) {
            guard next != currentSelectedIDs else { return }
            currentSelectedIDs = next
            if haptic {
                LoupeHaptics.selection()
            }
            onApplySelection?(next)
        }

        private func updateViewportTracking(gesture: UIGestureRecognizer, in scrollView: UIScrollView) {
            let contentPoint = gesture.location(in: scrollView)
            let viewportPoint = CGPoint(
                x: contentPoint.x - scrollView.contentOffset.x,
                y: contentPoint.y - scrollView.contentOffset.y
            )
            lastViewportPoint = viewportPoint

            let speed = AutoScrollSpeed.velocityPointsPerSecond(
                viewportY: viewportPoint.y,
                visibleTop: scrollView.adjustedContentInset.top,
                visibleBottom: scrollView.bounds.height - scrollView.adjustedContentInset.bottom
            )
            if abs(speed) > 0.1 {
                startAutoScrollIfNeeded()
            } else {
                stopAutoScroll()
            }
        }

        private func startAutoScrollIfNeeded() {
            guard displayLink == nil else { return }
            lastAutoScrollTimestamp = 0
            let proxy = DisplayLinkProxy(target: self)
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        private func stopAutoScroll() {
            displayLink?.invalidate()
            displayLink = nil
            lastAutoScrollTimestamp = 0
        }

        func handleAutoScrollTick(_ link: CADisplayLink) {
            guard activeSession != nil,
                  let scrollView = attachedScrollView,
                  let anchorView,
                  let viewportPoint = lastViewportPoint else {
                stopAutoScroll()
                return
            }

            let dt: CGFloat
            if lastAutoScrollTimestamp == 0 {
                dt = 1.0 / 60.0
            } else {
                dt = CGFloat(min(0.05, max(0.001, link.timestamp - lastAutoScrollTimestamp)))
            }
            lastAutoScrollTimestamp = link.timestamp

            let speed = AutoScrollSpeed.velocityPointsPerSecond(
                viewportY: viewportPoint.y,
                visibleTop: scrollView.adjustedContentInset.top,
                visibleBottom: scrollView.bounds.height - scrollView.adjustedContentInset.bottom
            )
            guard abs(speed) > 0.1 else {
                stopAutoScroll()
                return
            }

            let minY = -scrollView.adjustedContentInset.top
            let maxY = max(
                minY,
                scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
            )
            let targetY = max(minY, min(maxY, scrollView.contentOffset.y + speed * dt))
            if abs(targetY - scrollView.contentOffset.y) < 0.25 {
                return
            }

            scrollView.contentOffset = CGPoint(x: scrollView.contentOffset.x, y: targetY)
            let updatedContentPoint = CGPoint(
                x: viewportPoint.x + scrollView.contentOffset.x,
                y: viewportPoint.y + scrollView.contentOffset.y
            )
            let gridPoint = scrollView.convert(updatedContentPoint, to: anchorView)
            updateSession(atGridPoint: gridPoint)
        }

        private func endActiveSession() {
            stopAutoScroll()
            activeSession = nil
            activeGesture = nil
            lastViewportPoint = nil
            dragSelectPan.isEnabled = isSelectionMode
        }

        private static func findEnclosingScrollView(from view: UIView) -> UIScrollView? {
            var current: UIView? = view.superview
            while let candidate = current {
                if let scrollView = candidate as? UIScrollView {
                    return scrollView
                }
                current = candidate.superview
            }
            return nil
        }
    }
}

/// Weak proxy preventing `CADisplayLink` from retaining `GridDragSelectionOverlay.Coordinator`.
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var target: GridDragSelectionOverlay.Coordinator?

    init(target: GridDragSelectionOverlay.Coordinator) {
        self.target = target
    }

    @objc func tick(_ link: CADisplayLink) {
        target?.handleAutoScrollTick(link)
    }
}
