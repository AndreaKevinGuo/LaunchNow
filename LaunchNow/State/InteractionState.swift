import AppKit
import Combine
import CoreGraphics
import Foundation

/// High-frequency drag preview state isolated from the main grid view hierarchy.
/// Updating `position` at 120Hz ONLY redraws the floating drag preview overlay —
/// zero grid tiles are re-evaluated while dragging!
@MainActor
final class DragOverlayController: ObservableObject {
    @Published var item: LaunchpadItem? = nil
    @Published var position: CGPoint = .zero
    @Published var scale: CGFloat = 1.18
    @Published var opacity: Double = 1.0
    @Published var isOptionLockMode: Bool = false

    func begin(item: LaunchpadItem, at position: CGPoint, scale: CGFloat = 1.18) {
        self.item = item
        self.position = position
        self.scale = scale
        self.opacity = 1.0
    }

    func updatePosition(_ position: CGPoint) {
        if hypot(self.position.x - position.x, self.position.y - position.y) >= 0.25 {
            self.position = position
        }
    }

    func reset() {
        item = nil
        position = .zero
        scale = 1.18
        opacity = 1.0
    }
}

/// Manages the 2.0-second spring-loaded folder dwell timer while dragging an app over another
/// app or folder. Drives a pure GPU ring animation with ZERO 60fps main-thread timer ticks!
@MainActor
final class SpringHoverController: ObservableObject {
    /// Identifier of the currently hovered target (`LaunchpadItem.id`) once visual cue activates.
    @Published private(set) var activeCueTargetID: String? = nil
    /// Unique token incremented per dwell session to trigger a clean GPU ring fill animation.
    @Published private(set) var cueToken: UUID = UUID()

    private var trackedTargetID: String? = nil
    private var dwellTask: Task<Void, Never>? = nil

    /// Total hover duration before automatically opening the folder.
    let totalDwellDuration: TimeInterval = 2.0
    /// Brief quiet grace period before showing the ring so quick drag-and-drop stays clean.
    let visualCueDelay: TimeInterval = 0.35

    var ringFillDuration: TimeInterval {
        max(0.1, totalDwellDuration - visualCueDelay)
    }

    func updateHover(targetID: String?, onSpringOpen: @escaping @MainActor () -> Void) {
        guard let targetID else {
            cancel()
            return
        }
        // Already tracking this exact target — keep countdown running smoothly even if cursor moves slightly!
        if trackedTargetID == targetID { return }

        cancel()
        trackedTargetID = targetID
        let delay = visualCueDelay
        let remaining = ringFillDuration

        dwellTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.trackedTargetID == targetID else { return }

            self.cueToken = UUID()
            self.activeCueTargetID = targetID

            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, self.trackedTargetID == targetID else { return }

            self.trackedTargetID = nil
            self.activeCueTargetID = nil
            self.dwellTask = nil
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            onSpringOpen()
        }
    }

    func cancel() {
        dwellTask?.cancel()
        dwellTask = nil
        trackedTargetID = nil
        if activeCueTargetID != nil {
            activeCueTargetID = nil
        }
    }
}

/// Non-observed interaction flags checked inside hover callbacks and background warmup
/// without triggering SwiftUI diffs!
@MainActor
enum InteractionFlags {
    static var isPagingActive: Bool = false {
        didSet {
            if oldValue != isPagingActive {
                IconCacheService.shared.setPagingActive(isPagingActive)
            }
        }
    }
}

/// Isolated page-dot indicator coordinator observed ONLY by `PageIndicatorView`, so updating the
/// highlighted dot immediately upon swipe release causes ZERO `LaunchpadView` body evaluations!
@MainActor
final class PageIndicatorCoordinator: ObservableObject {
    @Published var pendingTargetPage: Int? = nil

    func setPending(_ page: Int?) {
        if pendingTargetPage != page {
            pendingTargetPage = page
        }
    }
}

/// High-frequency horizontal scroll coordinator observed ONLY by `ScrollOffsetModifier`!
/// Publishes synchronously on MainActor (NSEvent local monitor already runs on MainActor at exact
/// display/trackpad cadence) for zero-frame-lag 120Hz tracking and zero parent-view diffs.
@MainActor
final class ScrollInteractionCoordinator: ObservableObject {
    @Published private(set) var renderedOffset: CGFloat = 0

    var accumulatedScrollX: CGFloat = 0
    var pendingSettleTargetPage: Int? = nil
    private(set) var recentVelocityX: CGFloat = 0

    private var lastEventTime: TimeInterval = 0

    func beginInteractiveGesture() {
        accumulatedScrollX = 0
        recentVelocityX = 0
        lastEventTime = ProcessInfo.processInfo.systemUptime
        publishImmediately(0)
    }

    func recordDelta(_ deltaX: CGFloat, proposedOffset: CGFloat) {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = now - lastEventTime
        if dt > 0.001 && dt < 0.2 {
            let instantVelocity = deltaX / CGFloat(dt)
            recentVelocityX = recentVelocityX * 0.55 + instantVelocity * 0.45
        } else if dt >= 0.2 {
            recentVelocityX = 0
        }
        lastEventTime = now
        if abs(renderedOffset - proposedOffset) >= 0.1 {
            renderedOffset = proposedOffset
        }
    }

    func finishInteractiveGesture() {
        accumulatedScrollX = 0
        recentVelocityX = 0
    }

    func publishImmediately(_ offset: CGFloat) {
        if renderedOffset != offset {
            renderedOffset = offset
        }
    }

    func resetAll() {
        accumulatedScrollX = 0
        recentVelocityX = 0
        pendingSettleTargetPage = nil
        if renderedOffset != 0 {
            renderedOffset = 0
        }
    }
}

/// Lightweight monotonic-clock cooldown tracker for edge page flipping during drag.
@MainActor
final class PageFlipCooldown {
    private var lastFlipUptime: TimeInterval = 0
    var interval: TimeInterval = 0.45

    func canFlip() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return (now - lastFlipUptime) >= interval
    }

    func recordFlip() {
        lastFlipUptime = ProcessInfo.processInfo.systemUptime
    }

    func reset() {
        lastFlipUptime = 0
    }
}
