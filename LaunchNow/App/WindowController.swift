import AppKit
import Combine
import QuartzCore
import SwiftData
import SwiftUI

extension Notification.Name {
    static let launchpadWindowShown = Notification.Name("LaunchpadWindowShown")
    static let launchpadWindowHidden = Notification.Name("LaunchpadWindowHidden")
    static let launchpadFocusSearchField = Notification.Name("LaunchpadFocusSearchField")
}

final class BorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Manages the Launchpad borderless window lifecycle, fullscreen/windowed transitions,
/// multi-monitor positioning, resize persistence, and interactive 4-finger pinch preview.
@MainActor
final class LaunchpadWindowController: NSObject, NSWindowDelegate {

    private enum GesturePreviewMode {
        case showing
        case hiding
    }

    private enum GestureCommittedAction {
        case show
        case hide
    }

    private let appStore: AppStore
    private let modelContainer: ModelContainer?
    private(set) var window: NSWindow?

    private let minimumContentSize = NSSize(width: 800, height: 600)
    private var cancellables = Set<AnyCancellable>()

    // Interactive pinch preview state (fullscreen mode)
    private var gesturePreviewMode: GesturePreviewMode?
    private var gesturePreviewMadeVisible = false
    private var gesturePreviewTargetRect: NSRect?
    private var gestureCommittedAction: GestureCommittedAction?
    private var gesturePreviewProgress: CGFloat = 0
    private var gestureContinuityProgress: CGFloat?
    private var gesturePreviewActivated = false
    private var gestureSearchFocusAssigned = false

    private var isAnimatingWindowTransition = false
    private var isRecentering = false
    private var isModalPanelActive = false
    private var lastShowUptime: TimeInterval = 0

    private let showStartScale: CGFloat = 1.32
    private let previewActivationProgress: CGFloat = 0.08
    private let gestureCompletionProgressThreshold: CGFloat = 0.50
    private let previewSmoothingFactor: CGFloat = 0.42

    private static let windowFrameDefaultsKey = "savedWindowFrame"

    private var savedWindowFrame: NSRect? {
        get {
            guard let dict = UserDefaults.standard.dictionary(forKey: Self.windowFrameDefaultsKey),
                  let x = dict["x"] as? CGFloat,
                  let y = dict["y"] as? CGFloat,
                  let w = dict["width"] as? CGFloat,
                  let h = dict["height"] as? CGFloat,
                  w >= minimumContentSize.width,
                  h >= minimumContentSize.height else {
                return nil
            }
            return NSRect(x: x, y: y, width: w, height: h)
        }
        set {
            guard let rect = newValue else {
                UserDefaults.standard.removeObject(forKey: Self.windowFrameDefaultsKey)
                return
            }
            let dict: [String: CGFloat] = [
                "x": rect.origin.x,
                "y": rect.origin.y,
                "width": rect.width,
                "height": rect.height
            ]
            UserDefaults.standard.set(dict, forKey: Self.windowFrameDefaultsKey)
        }
    }

    var isVisible: Bool {
        window?.isVisible == true
    }

    init(appStore: AppStore, modelContainer: ModelContainer?) {
        self.appStore = appStore
        self.modelContainer = modelContainer
        super.init()
        setupWindow()
        bindSettings()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Window Setup

    private func setupWindow() {
        let initialScreen = activeScreen()
        let rect: NSRect
        if let initialScreen {
            rect = appStore.isFullscreenMode
                ? initialScreen.frame
                : centeredRect(for: initialScreen, savedFrame: savedWindowFrame)
        } else {
            rect = NSRect(x: 0, y: 0, width: 960, height: 720)
        }

        let styleMask: NSWindow.StyleMask = appStore.isFullscreenMode
            ? [.borderless, .fullSizeContentView]
            : [.borderless, .fullSizeContentView, .resizable]

        let createdWindow = BorderlessWindow(
            contentRect: rect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        createdWindow.delegate = self
        createdWindow.isMovable = false
        createdWindow.level = .floating
        createdWindow.collectionBehavior = [.transient, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        // Non-opaque with clear background eliminates dark corner halo artifacts on rounded windowed mode!
        createdWindow.isOpaque = false
        createdWindow.backgroundColor = .clear
        createdWindow.hasShadow = !appStore.isFullscreenMode
        createdWindow.contentAspectRatio = appStore.isFullscreenMode ? .zero : NSSize(width: 4, height: 3)
        createdWindow.contentMinSize = minimumContentSize
        createdWindow.minSize = createdWindow.frameRect(forContentRect: NSRect(origin: .zero, size: minimumContentSize)).size
        createdWindow.isReleasedWhenClosed = false

        let rootView = LaunchpadView(appStore: appStore)
        if let modelContainer {
            createdWindow.contentView = NSHostingView(rootView: rootView.modelContainer(modelContainer))
        } else {
            createdWindow.contentView = NSHostingView(rootView: rootView)
        }

        window = createdWindow
        applyCornerRadius()
        resetContentLayer()
        createdWindow.alphaValue = 1

        if !appStore.isFullscreenMode {
            appStore.referenceContentSize = rect.size
        }
    }

    private func bindSettings() {
        appStore.settings.$isFullscreenMode
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] isFullscreen in
                self?.updateWindowMode(isFullscreen: isFullscreen)
            }
            .store(in: &cancellables)

        appStore.settings.$isGlobalPinchEnabled
            .combineLatest(appStore.settings.$isFullscreenMode)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .sink { [weak self] isEnabled, isFullscreen in
                self?.configurePinchMonitor(isEnabled: isEnabled, isFullscreen: isFullscreen)
            }
            .store(in: &cancellables)
    }

    private func configurePinchMonitor(isEnabled: Bool, isFullscreen: Bool) {
        if isEnabled {
            if isFullscreen {
                GlobalPinchGestureMonitor.shared.start(
                    promptForAccessibility: true,
                    onPinchIn: { [weak self] in self?.registerGestureCommit(.show) },
                    onPinchOut: { [weak self] in self?.registerGestureCommit(.hide) },
                    onProgress: { [weak self] direction, progress in
                        self?.applyGestureProgress(direction: direction, progress: progress)
                    },
                    onGestureEnded: { [weak self] in
                        self?.finishGesturePreview()
                    }
                )
            } else {
                GlobalPinchGestureMonitor.shared.start(
                    promptForAccessibility: true,
                    onPinchIn: { [weak self] in self?.requestShowWindow() },
                    onPinchOut: { [weak self] in self?.requestHideWindow() },
                    onProgress: { _, _ in },
                    onGestureEnded: {}
                )
            }
        } else {
            GlobalPinchGestureMonitor.shared.stop()
            cancelGesturePreview()
        }
    }

    // MARK: - Show / Hide / Toggle

    func toggleWindow() {
        if isVisible {
            requestHideWindow()
        } else {
            requestShowWindow()
        }
    }

    func openSettingsWindow() {
        if !isVisible {
            requestShowWindow { [weak self] in
                self?.appStore.isSetting = true
            }
        } else {
            appStore.isSetting = true
        }
    }

    /// Runs a modal NSOpenPanel / NSSavePanel without triggering auto-hide on resign-key.
    func runModalPanel<T>(_ block: () -> T) -> T {
        isModalPanelActive = true
        defer { isModalPanelActive = false }
        return block()
    }

    func requestShowWindow(completion: (() -> Void)? = nil) {
        guard let window else {
            completion?()
            return
        }
        guard !window.isVisible else {
            activateWindowAndFocus(window, focusSearch: appStore.openFolder == nil && !appStore.isSetting)
            completion?()
            return
        }
        guard !isAnimatingWindowTransition else {
            completion?()
            return
        }
        performShowTransition(window: window, completion: completion)
    }

    func requestHideWindow(completion: (() -> Void)? = nil) {
        guard let window else {
            completion?()
            return
        }
        guard window.isVisible else {
            completion?()
            return
        }
        guard !isAnimatingWindowTransition else {
            completion?()
            return
        }
        if !appStore.isFullscreenMode {
            savedWindowFrame = window.frame
        }
        performHideTransition(window: window, completion: completion)
    }

    func saveCurrentFrameBeforeTermination() {
        if let window, !appStore.isFullscreenMode, window.isVisible {
            savedWindowFrame = window.frame
        }
    }

    // MARK: - Window Activation & Focus

    /// Reliably activates LaunchNow (even as an `LSUIElement` accessory app woken over another
    /// foreground app via Dock, hotkey, menu bar, or trackpad gesture) and gives the window key focus.
    private func activateWindowAndFocus(_ window: NSWindow, focusSearch: Bool) {
        lastShowUptime = ProcessInfo.processInfo.systemUptime
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        window.collectionBehavior = [.transient, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        window.orderFrontRegardless()
        window.makeMain()
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        if focusSearch {
            NotificationCenter.default.post(name: .launchpadFocusSearchField, object: nil)
        }

        // Re-assert across 1–2 frames in case WindowServer finishes LSUIElement activation asynchronously.
        let reinforceFocus: @MainActor () -> Void = { [weak self, weak window] in
            guard let self, let window, window.isVisible else { return }
            if !NSApp.isActive || !window.isKeyWindow {
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                NSApp.activate(ignoringOtherApps: true)
                window.orderFrontRegardless()
                window.makeMain()
                window.makeKeyAndOrderFront(nil)
                window.makeKey()
            }
            if focusSearch && self.appStore.openFolder == nil && !self.appStore.isSetting {
                NotificationCenter.default.post(name: .launchpadFocusSearchField, object: nil)
                if !(window.firstResponder is NSTextView),
                   let searchField = self.findFirstEditableTextField(in: window.contentView) {
                    window.makeFirstResponder(searchField)
                }
            }
        }
        DispatchQueue.main.async(execute: reinforceFocus)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: reinforceFocus)
    }

    private func findFirstEditableTextField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable, field.isEnabled, !field.isHidden {
            return field
        }
        for subview in view.subviews {
            if let found = findFirstEditableTextField(in: subview) {
                return found
            }
        }
        return nil
    }

    @objc private func handleApplicationDidBecomeActive() {
        guard let window, window.isVisible, !isAnimatingWindowTransition else { return }
        if !window.isKeyWindow {
            window.makeMain()
            window.makeKeyAndOrderFront(nil)
            window.makeKey()
        }
        if appStore.openFolder == nil && !appStore.isSetting && !(window.firstResponder is NSTextView) {
            NotificationCenter.default.post(name: .launchpadFocusSearchField, object: nil)
            if let searchField = findFirstEditableTextField(in: window.contentView) {
                window.makeFirstResponder(searchField)
            }
        }
    }

    // MARK: - Window Transitions

    private func performShowTransition(window: NSWindow, completion: (() -> Void)? = nil) {
        isAnimatingWindowTransition = true
        resetGesturePreviewState()

        if let targetRect = targetRectForActiveScreen() {
            window.setFrame(targetRect, display: true)
            if !appStore.isFullscreenMode {
                appStore.referenceContentSize = targetRect.size
            }
        }
        applyCornerRadius()
        activateWindowAndFocus(window, focusSearch: true)

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            resetContentLayer()
            isAnimatingWindowTransition = false
            finalizeShownState()
            completion?()
            return
        }

        if appStore.isFullscreenMode {
            gesturePreviewTargetRect = window.frame
            gesturePreviewMode = .showing
            gesturePreviewMadeVisible = true
            gesturePreviewActivated = true
            applyPreviewVisual(scale: previewScale(for: 0), alpha: previewAlpha(for: 0))
            animatePreviewVisual(toScale: 1, alpha: 1, duration: 0.2) { [weak self] in
                guard let self else { return }
                self.isAnimatingWindowTransition = false
                self.finalizeShownState()
                completion?()
            }
        } else {
            guard let layer = window.contentView?.layer else {
                isAnimatingWindowTransition = false
                finalizeShownState()
                completion?()
                return
            }
            configurePreviewLayerGeometry()
            animateWindowedTransition(layer: layer, showing: true, duration: 0.16) { [weak self] in
                guard let self else { return }
                self.isAnimatingWindowTransition = false
                self.finalizeShownState()
                completion?()
            }
        }
    }

    private func performHideTransition(window: NSWindow, completion: (() -> Void)? = nil) {
        isAnimatingWindowTransition = true
        resetGesturePreviewState()

        // IMPORTANT: Animate out IN-PLACE on the window's current screen!
        // Never move the window to another monitor during hide.
        applyCornerRadius()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            isAnimatingWindowTransition = false
            finalizeHiddenState()
            completion?()
            return
        }

        if appStore.isFullscreenMode {
            gesturePreviewTargetRect = window.frame
            gesturePreviewMode = .hiding
            gesturePreviewActivated = true
            applyPreviewVisual(scale: 1, alpha: 1)
            animatePreviewVisual(toScale: previewScale(for: 0), alpha: previewAlpha(for: 0), duration: 0.18) { [weak self] in
                guard let self else { return }
                self.isAnimatingWindowTransition = false
                self.finalizeHiddenState()
                completion?()
            }
        } else {
            guard let layer = window.contentView?.layer else {
                isAnimatingWindowTransition = false
                finalizeHiddenState()
                completion?()
                return
            }
            configurePreviewLayerGeometry()
            animateWindowedTransition(layer: layer, showing: false, duration: 0.14) { [weak self] in
                guard let self else { return }
                self.isAnimatingWindowTransition = false
                self.finalizeHiddenState()
                completion?()
            }
        }
    }

    private func finalizeShownState() {
        guard let window else { return }
        resetGesturePreviewState()
        resetContentLayer()
        window.alphaValue = 1
        activateWindowAndFocus(window, focusSearch: appStore.openFolder == nil && !appStore.isSetting)
        NotificationCenter.default.post(name: .launchpadWindowShown, object: nil)
    }

    private func finalizeHiddenState() {
        if let window, !appStore.isFullscreenMode {
            savedWindowFrame = window.frame
        }
        resetGesturePreviewState()
        window?.orderOut(nil)
        resetContentLayer()
        window?.alphaValue = 1
        appStore.handleWindowDidHide()
        NotificationCenter.default.post(name: .launchpadWindowHidden, object: nil)
    }

    func updateWindowMode(isFullscreen: Bool) {
        guard let window else { return }
        guard let screen = resolveScreen(for: window) ?? activeScreen() else { return }

        let targetFrame = isFullscreen ? screen.frame : calculateDefaultContentRect(for: screen)
        let newStyleMask: NSWindow.StyleMask = isFullscreen
            ? [.borderless, .fullSizeContentView]
            : [.borderless, .fullSizeContentView, .resizable]

        window.styleMask = newStyleMask
        window.hasShadow = !isFullscreen
        window.contentAspectRatio = isFullscreen ? .zero : NSSize(width: 4, height: 3)
        window.setFrame(targetFrame, display: true)

        if isFullscreen {
            savedWindowFrame = nil
        } else {
            appStore.referenceContentSize = targetFrame.size
        }

        resetGesturePreviewState()
        resetContentLayer()
        applyCornerRadius()
    }

    private func applyCornerRadius() {
        guard let contentView = window?.contentView else { return }
        contentView.wantsLayer = true
        contentView.layer?.cornerRadius = appStore.isFullscreenMode ? 0 : 30
        contentView.layer?.masksToBounds = true
        contentView.layer?.allowsEdgeAntialiasing = true
        configurePreviewLayerGeometry()
    }

    // MARK: - Core Animation Helpers

    private func animateWindowedTransition(
        layer: CALayer,
        showing: Bool,
        duration: CFTimeInterval,
        completion: @escaping () -> Void
    ) {
        let fromOpacity: Float = showing ? 0 : 1
        let toOpacity: Float = showing ? 1 : 0
        let fromScale: CGFloat = showing ? 0.96 : 1.0
        let toScale: CGFloat = showing ? 1.0 : 0.97

        let timing = CAMediaTimingFunction(name: showing ? .easeOut : .easeIn)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = fromOpacity
        opacityAnim.toValue = toOpacity
        opacityAnim.duration = duration
        opacityAnim.timingFunction = timing

        let scaleAnim = CABasicAnimation(keyPath: "transform")
        scaleAnim.fromValue = CATransform3DMakeScale(fromScale, fromScale, 1)
        scaleAnim.toValue = CATransform3DMakeScale(toScale, toScale, 1)
        scaleAnim.duration = duration
        scaleAnim.timingFunction = timing

        layer.opacity = toOpacity
        layer.transform = CATransform3DMakeScale(toScale, toScale, 1)
        layer.add(opacityAnim, forKey: "launchnow.opacity")
        layer.add(scaleAnim, forKey: "launchnow.transform")
        CATransaction.commit()
    }

    private func animatePreviewVisual(
        toScale scale: CGFloat,
        alpha: CGFloat,
        duration: CFTimeInterval = 0.2,
        completion: (() -> Void)?
    ) {
        guard appStore.isFullscreenMode, let contentLayer = window?.contentView?.layer else {
            completion?()
            return
        }
        configurePreviewLayerGeometry()
        let timing = CAMediaTimingFunction(name: .easeOut)
        let currentOpacity = contentLayer.presentation()?.opacity ?? contentLayer.opacity
        let currentTransform = contentLayer.presentation()?.transform ?? contentLayer.transform
        let targetOpacity = Float(alpha)
        let targetTransform = CATransform3DMakeScale(scale, scale, 1)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)

        let opacityAnimation = CABasicAnimation(keyPath: "opacity")
        opacityAnimation.fromValue = currentOpacity
        opacityAnimation.toValue = targetOpacity
        opacityAnimation.duration = duration
        opacityAnimation.timingFunction = timing

        let transformAnimation = CABasicAnimation(keyPath: "transform")
        transformAnimation.fromValue = currentTransform
        transformAnimation.toValue = targetTransform
        transformAnimation.duration = duration
        transformAnimation.timingFunction = timing

        contentLayer.opacity = targetOpacity
        contentLayer.transform = targetTransform
        contentLayer.add(opacityAnimation, forKey: "launchnow.opacity")
        contentLayer.add(transformAnimation, forKey: "launchnow.transform")
        CATransaction.commit()
    }

    private func applyPreviewVisual(scale: CGFloat, alpha: CGFloat) {
        guard appStore.isFullscreenMode, let contentLayer = window?.contentView?.layer else { return }
        configurePreviewLayerGeometry()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        contentLayer.opacity = Float(alpha)
        CATransaction.commit()
    }

    private func resetContentLayer() {
        guard let contentLayer = window?.contentView?.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.removeAnimation(forKey: "launchnow.opacity")
        contentLayer.removeAnimation(forKey: "launchnow.transform")
        contentLayer.transform = CATransform3DIdentity
        contentLayer.opacity = 1
        CATransaction.commit()
    }

    private func configurePreviewLayerGeometry() {
        guard let contentView = window?.contentView, let contentLayer = contentView.layer else { return }
        contentLayer.bounds = contentView.bounds
        contentLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        contentLayer.position = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    // MARK: - Interactive 4-Finger Pinch Preview (Fullscreen Mode)

    private func applyGestureProgress(direction: GlobalPinchGestureDirection, progress: CGFloat) {
        guard let window, !isAnimatingWindowTransition else { return }
        let clamped = max(0, min(1, progress))

        if gesturePreviewMode == nil {
            gesturePreviewMode = window.isVisible ? .hiding : .showing
            gesturePreviewTargetRect = window.isVisible ? window.frame : targetRectForActiveScreen()
        }
        transitionPreviewModeIfNeeded(for: direction)

        guard let mode = gesturePreviewMode, let targetRect = gesturePreviewTargetRect else { return }
        let resolved = resolvedProgress(for: direction, progress: clamped)
        let smoothed = smoothedPreviewProgress(for: mode, targetProgress: resolved)
        gesturePreviewProgress = smoothed
        if smoothed >= previewActivationProgress {
            gesturePreviewActivated = true
        }

        switch mode {
        case .showing:
            guard direction == .pinchIn, gesturePreviewActivated else { return }
            if !window.isVisible {
                gesturePreviewMadeVisible = true
                window.setFrame(targetRect, display: true)
                applyCornerRadius()
                applyPreviewVisual(scale: previewScale(for: smoothed), alpha: previewAlpha(for: smoothed))
                window.orderFrontRegardless()
                ensureSearchFieldFocusDuringShowGesture(window: window)
                return
            }
            ensureSearchFieldFocusDuringShowGesture(window: window)
            applyPreviewVisual(scale: previewScale(for: smoothed), alpha: previewAlpha(for: smoothed))

        case .hiding:
            guard direction == .pinchOut, window.isVisible, gesturePreviewActivated else { return }
            let reversibleProgress = 1 - smoothed
            applyPreviewVisual(scale: previewScale(for: reversibleProgress), alpha: previewAlpha(for: reversibleProgress))
        }
    }

    private func registerGestureCommit(_ action: GestureCommittedAction) {
        switch (gesturePreviewMode, action) {
        case (.showing, .show), (.hiding, .hide):
            gestureCommittedAction = action
        default:
            break
        }
    }

    private func finishGesturePreview() {
        guard let window else { return }
        defer { resetGesturePreviewState() }
        guard let mode = gesturePreviewMode, gesturePreviewTargetRect != nil, gesturePreviewActivated else { return }

        switch mode {
        case .showing where shouldCompleteCurrentGesture():
            activateWindowAndFocus(window, focusSearch: true)
            animatePreviewVisual(toScale: 1, alpha: 1) { [weak self] in
                self?.finalizeShownState()
            }
        case .showing:
            rollbackToHidden(window: window)
        case .hiding where shouldCompleteCurrentGesture():
            animatePreviewVisual(toScale: previewScale(for: 0), alpha: previewAlpha(for: 0)) { [weak self] in
                self?.finalizeHiddenState()
            }
        case .hiding:
            animatePreviewVisual(toScale: 1, alpha: 1, completion: nil)
        }
    }

    private func cancelGesturePreview() {
        guard let window else { return }
        if !appStore.isFullscreenMode, window.isVisible {
            savedWindowFrame = window.frame
        }
        if let targetRect = gesturePreviewTargetRect {
            window.setFrame(targetRect, display: true)
            resetContentLayer()
            if gesturePreviewMadeVisible {
                window.orderOut(nil)
            }
        }
        resetGesturePreviewState()
    }

    private func resetGesturePreviewState() {
        gesturePreviewMode = nil
        gesturePreviewMadeVisible = false
        gesturePreviewTargetRect = nil
        gestureCommittedAction = nil
        gesturePreviewProgress = 0
        gestureContinuityProgress = nil
        gesturePreviewActivated = false
        gestureSearchFocusAssigned = false
    }

    private func rollbackToHidden(window: NSWindow) {
        guard gesturePreviewMadeVisible else { return }
        animatePreviewVisual(toScale: previewScale(for: 0), alpha: previewAlpha(for: 0)) { [weak self] in
            window.orderOut(nil)
            self?.resetContentLayer()
            window.alphaValue = 1
        }
    }

    private func ensureSearchFieldFocusDuringShowGesture(window: NSWindow) {
        guard !gestureSearchFocusAssigned else { return }
        activateWindowAndFocus(window, focusSearch: true)
        gestureSearchFocusAssigned = true
    }

    private func transitionPreviewModeIfNeeded(for direction: GlobalPinchGestureDirection) {
        switch (gesturePreviewMode, direction) {
        case (.showing, .pinchOut):
            gesturePreviewMode = .hiding
            gestureCommittedAction = nil
            gestureContinuityProgress = currentPreviewProgress(for: .hiding)
        case (.hiding, .pinchIn):
            gesturePreviewMode = .showing
            gestureCommittedAction = nil
            gestureContinuityProgress = currentPreviewProgress(for: .showing)
        default:
            break
        }
    }

    private func resolvedProgress(for direction: GlobalPinchGestureDirection, progress: CGFloat) -> CGFloat {
        let continuity = gestureContinuityProgress ?? 0
        let base: CGFloat
        switch (gestureCommittedAction, gesturePreviewMode, direction) {
        case (.show, .showing, .pinchIn), (.hide, .hiding, .pinchOut):
            base = 1
        default:
            base = progress
        }
        let resolved = max(base, continuity)
        gestureContinuityProgress = base >= continuity ? nil : resolved
        return resolved
    }

    private func shouldCompleteCurrentGesture() -> Bool {
        if let action = gestureCommittedAction {
            switch (gesturePreviewMode, action) {
            case (.showing, .show), (.hiding, .hide):
                return true
            default:
                break
            }
        }
        return gesturePreviewProgress >= gestureCompletionProgressThreshold
    }

    private func smoothedPreviewProgress(for mode: GesturePreviewMode, targetProgress: CGFloat) -> CGFloat {
        guard gesturePreviewActivated else { return targetProgress }
        let current = currentPreviewProgress(for: mode)
        if abs(targetProgress - current) < 0.02 { return targetProgress }
        return current + (targetProgress - current) * previewSmoothingFactor
    }

    private func currentPreviewProgress(for mode: GesturePreviewMode) -> CGFloat {
        let scale = currentPreviewScale()
        let visibleProgress = max(0, min(1, (showStartScale - scale) / (showStartScale - 1)))
        return mode == .showing ? visibleProgress : (1 - visibleProgress)
    }

    private func currentPreviewScale() -> CGFloat {
        guard let contentLayer = window?.contentView?.layer else { return 1 }
        let activeTransform = contentLayer.presentation()?.transform ?? contentLayer.transform
        return max(1, CGFloat(activeTransform.m11))
    }

    private func previewScale(for progress: CGFloat) -> CGFloat {
        showStartScale - (showStartScale - 1) * progress
    }

    private func previewAlpha(for progress: CGFloat) -> CGFloat {
        max(0, (progress - 0.12) / 0.88)
    }

    // MARK: - Multi-Monitor & Geometry (Zero Force-Unwraps!)

    private func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func resolveScreen(for window: NSWindow) -> NSScreen? {
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        if let hit = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return hit
        }
        if let ws = window.screen, NSScreen.screens.contains(ws) {
            return ws
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func targetRectForActiveScreen() -> NSRect? {
        guard let screen = activeScreen() else { return nil }
        if appStore.isFullscreenMode {
            return screen.frame
        }
        return centeredRect(for: screen, savedFrame: savedWindowFrame)
    }

    private func calculateDefaultContentRect(for screen: NSScreen) -> NSRect {
        let visibleFrame = screen.visibleFrame
        let frame = screen.frame
        let width = max(visibleFrame.width * 0.4, minimumContentSize.width, minimumContentSize.height * 4 / 3)
        let height = width * 3 / 4
        return NSRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }

    private func centeredRect(for screen: NSScreen, savedFrame: NSRect?) -> NSRect {
        let visibleFrame = screen.visibleFrame
        let frame = screen.frame
        let maxW = visibleFrame.width * 0.94
        let maxH = visibleFrame.height * 0.92
        let rawW = max(savedFrame?.width ?? visibleFrame.width * 0.4, minimumContentSize.width, minimumContentSize.height * 4 / 3)
        let width = min(rawW, max(minimumContentSize.width, maxW))
        let rawH = savedFrame?.height ?? (width * 3 / 4)
        let height = min(max(rawH, minimumContentSize.height), max(minimumContentSize.height, maxH))
        return NSRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
    }

    @objc private func handleScreenParametersDidChange() {
        guard let window, let screen = resolveScreen(for: window) else { return }
        if appStore.isFullscreenMode {
            window.setFrame(screen.frame, display: true)
            return
        }
        let targetRect = centeredRect(for: screen, savedFrame: savedWindowFrame)
        window.setFrame(targetRect, display: true)
        savedWindowFrame = targetRect
    }

    // MARK: - NSWindowDelegate

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let contentSize = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let clamped = NSSize(
            width: max(contentSize.width, minimumContentSize.width),
            height: max(contentSize.height, minimumContentSize.height)
        )
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: clamped)).size
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !appStore.isFullscreenMode, !isAnimatingWindowTransition else { return }
        guard let window = notification.object as? NSWindow, window.isVisible else { return }
        guard let screen = resolveScreen(for: window) else { return }

        // Smoothly recenter after live resize ends so resizing never fights the user's cursor!
        guard !isRecentering else { return }
        isRecentering = true
        defer { isRecentering = false }

        let visibleFrame = screen.visibleFrame
        let size = window.frame.size
        let centeredX = min(max(visibleFrame.minX, visibleFrame.midX - size.width / 2), visibleFrame.maxX - size.width)
        let centeredY = min(max(visibleFrame.minY, visibleFrame.midY - size.height / 2), visibleFrame.maxY - size.height)
        let targetRect = NSRect(origin: NSPoint(x: centeredX, y: centeredY), size: size)

        if abs(window.frame.origin.x - centeredX) > 1 || abs(window.frame.origin.y - centeredY) > 1 {
            window.animator().setFrame(targetRect, display: true)
        }
        savedWindowFrame = targetRect
        appStore.referenceContentSize = size
    }

    func windowDidResignKey(_ notification: Notification) { autoHideIfNeeded() }
    func windowDidResignMain(_ notification: Notification) { autoHideIfNeeded() }

    private func autoHideIfNeeded() {
        guard !appStore.isSetting,
              !isAnimatingWindowTransition,
              !isModalPanelActive,
              (ProcessInfo.processInfo.systemUptime - lastShowUptime) > 0.28,
              window?.attachedSheet == nil,
              NSApp.modalWindow == nil else {
            return
        }
        requestHideWindow()
    }
}
