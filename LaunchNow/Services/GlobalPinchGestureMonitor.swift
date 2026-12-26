import ApplicationServices
import CoreFoundation
import Darwin
import Foundation
import os

// MARK: - Private MultitouchSupport C Struct Layouts

private nonisolated struct MTPoint {
    var x: Float
    var y: Float
}

private nonisolated struct MTVector {
    var position: MTPoint
    var velocity: MTPoint
}

private nonisolated struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var pathIndex: Int32
    var state: UInt32
    var fingerID: Int32
    var handID: Int32
    var normalizedVector: MTVector
    var zTotal: Float
    var field9: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absoluteVector: MTVector
    var field14: Int32
    var field15: Int32
    var zDensity: Float
}

private typealias MTDeviceRef = UnsafeMutableRawPointer
private typealias MTContactCallback = @convention(c) (
    MTDeviceRef?,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32

private nonisolated let mtTouchStateMakeTouch: UInt32 = 3
private nonisolated let mtTouchStateTouching: UInt32 = 4
private nonisolated let mtTouchStateBreakTouch: UInt32 = 5

private nonisolated struct FrameTouch: Sendable {
    let id: Int32
    let x: CGFloat
    let y: CGFloat
    let vx: CGFloat
    let vy: CGFloat
}

private struct PinchSession {
    var fingerIDs = Set<Int32>()
    var initialRadius: CGFloat?
    var filteredRadius: CGFloat?
    var smoothedRadius: CGFloat?
    var lastTimestamp: Double = 0
    var velocity: CGFloat = 0
    var radiusHistory: [CGFloat] = []
}

nonisolated enum GlobalPinchGestureDirection: Sendable {
    case pinchIn
    case pinchOut
}

/// Global 4-finger trackpad pinch gesture monitor.
///
/// Key v3.0 fixes:
/// - Eliminates the `MTDeviceCreateList()` +1 CFArray memory leak (previously leaked every 5s!).
/// - Fast-path filters `< 4` finger frames inside the C callback so normal cursor/scroll usage
///   performs zero allocations and zero MainActor task hops.
/// - Uses hardware MultitouchSupport timestamps instead of `Date()` for smoother velocity math.
/// - Safe synchronous device stop before `dlclose` to avoid use-after-unload crashes.
@MainActor
final class GlobalPinchGestureMonitor {
    static let shared = GlobalPinchGestureMonitor()

    private var multitouch: MultitouchAPI?
    private var onPinchIn: (() -> Void)?
    private var onPinchOut: (() -> Void)?
    private var onProgress: ((GlobalPinchGestureDirection, CGFloat) -> Void)?
    private var onGestureEnded: (() -> Void)?
    private var lastRecognitionAt = Date.distantPast
    private var sessionsByDeviceID: [UInt: PinchSession] = [:]

    /// Lock-protected set of device IDs currently in a >=4-finger session so the high-frequency
    /// C callback can skip hopping to MainActor during normal 1–3 finger trackpad use.
    private nonisolated static let activeDeviceIDs = OSAllocatedUnfairLock(initialState: Set<UInt>())

    private nonisolated static let minimumTouchCount = 4
    private let pinchInRatioThreshold: CGFloat = 0.88
    private let pinchOutRatioThreshold: CGFloat = 1.12
    private let triggerCooldown: TimeInterval = 0.22
    private let radiusFilterFactor: CGFloat = 0.28
    private let progressDeadZone: CGFloat = 0.015
    private let minimumVelocityThreshold: CGFloat = 0.005
    private let swipeAngleThreshold: CGFloat = .pi / 3 // 60°
    private let demaAlpha: CGFloat = 0.3
    private let velocityChangeThreshold: CGFloat = 0.002
    private let accelerationThreshold: CGFloat = 0.01
    private let historyWindowSize = 5

    private init() {}

    func start(
        promptForAccessibility: Bool,
        onPinchIn: @escaping () -> Void,
        onPinchOut: @escaping () -> Void,
        onProgress: @escaping (GlobalPinchGestureDirection, CGFloat) -> Void,
        onGestureEnded: @escaping () -> Void
    ) {
        self.onPinchIn = onPinchIn
        self.onPinchOut = onPinchOut
        self.onProgress = onProgress
        self.onGestureEnded = onGestureEnded

        if promptForAccessibility {
            requestAccessibilityTrustIfNeeded()
        }

        if multitouch == nil {
            do {
                let api = try MultitouchAPI()
                try api.start()
                multitouch = api
            } catch {
                NSLog("LaunchNow: Global pinch monitor unavailable: \(String(describing: error))")
            }
        }
    }

    func stop() {
        Self.activeDeviceIDs.withLock { $0.removeAll() }
        sessionsByDeviceID.removeAll()
        onPinchIn = nil
        onPinchOut = nil
        onProgress = nil
        onGestureEnded = nil
        multitouch?.stop()
        multitouch = nil
    }

    fileprivate nonisolated static let callback: MTContactCallback = { device, touchesRawPointer, touchCount, timestamp, _ in
        let deviceID = device.map { UInt(bitPattern: $0) } ?? 0

        // Ultra-fast path: fewer than 4 raw touches on trackpad.
        if touchesRawPointer == nil || touchCount < Int32(minimumTouchCount) {
            let hadActiveSession = activeDeviceIDs.withLock { $0.remove(deviceID) != nil }
            if hadActiveSession {
                Task { @MainActor in
                    GlobalPinchGestureMonitor.shared.resetSession(for: deviceID)
                }
            }
            return 0
        }

        guard let touchesRawPointer else { return 0 }
        let count = Int(touchCount)
        let touchesPointer = touchesRawPointer.bindMemory(to: MTTouch.self, capacity: count)
        let buffer = UnsafeBufferPointer(start: touchesPointer, count: count)

        // First count active touches without heap allocation.
        var activeCount = 0
        for touch in buffer {
            if touch.state == mtTouchStateMakeTouch ||
               touch.state == mtTouchStateTouching ||
               touch.state == mtTouchStateBreakTouch {
                activeCount += 1
            }
        }

        guard activeCount >= minimumTouchCount else {
            let hadActiveSession = activeDeviceIDs.withLock { $0.remove(deviceID) != nil }
            if hadActiveSession {
                Task { @MainActor in
                    GlobalPinchGestureMonitor.shared.resetSession(for: deviceID)
                }
            }
            return 0
        }

        var activeTouches: [FrameTouch] = []
        activeTouches.reserveCapacity(activeCount)
        for touch in buffer {
            if touch.state == mtTouchStateMakeTouch ||
               touch.state == mtTouchStateTouching ||
               touch.state == mtTouchStateBreakTouch {
                activeTouches.append(FrameTouch(
                    id: touch.fingerID,
                    x: CGFloat(touch.normalizedVector.position.x),
                    y: CGFloat(touch.normalizedVector.position.y),
                    vx: CGFloat(touch.normalizedVector.velocity.x),
                    vy: CGFloat(touch.normalizedVector.velocity.y)
                ))
            }
        }

        _ = activeDeviceIDs.withLock { $0.insert(deviceID) }

        let touchesSnapshot = activeTouches
        Task { @MainActor in
            GlobalPinchGestureMonitor.shared.process(
                activeTouches: touchesSnapshot,
                timestamp: timestamp,
                deviceID: deviceID
            )
        }
        return 0
    }

    private func process(activeTouches: [FrameTouch], timestamp: Double, deviceID: UInt) {
        var session = sessionsByDeviceID[deviceID] ?? PinchSession()

        guard activeTouches.count >= Self.minimumTouchCount else {
            resetSession(for: deviceID)
            return
        }

        let touches = Array(activeTouches.sorted { $0.id < $1.id }.prefix(Self.minimumTouchCount))
        let ids = Set(touches.map(\.id))
        guard ids.count >= Self.minimumTouchCount else {
            resetSession(for: deviceID)
            return
        }

        if session.fingerIDs != ids {
            session = PinchSession()
            session.fingerIDs = ids
            sessionsByDeviceID[deviceID] = session
        }

        // Ignore 4-finger swipes (Mission Control / Spaces switching).
        let movingCount = touches.filter { hypot($0.vx, $0.vy) > minimumVelocityThreshold }.count
        if movingCount >= 3 && isSwipeGesture(touches: touches) {
            resetSession(for: deviceID)
            return
        }

        let invCount = 1.0 / CGFloat(touches.count)
        let centerX = touches.reduce(CGFloat.zero) { $0 + $1.x } * invCount
        let centerY = touches.reduce(CGFloat.zero) { $0 + $1.y } * invCount
        let radius = touches.reduce(CGFloat.zero) { partial, touch in
            partial + hypot(touch.x - centerX, touch.y - centerY)
        } * invCount

        let effectiveTimestamp = timestamp > 0 ? timestamp : ProcessInfo.processInfo.systemUptime

        if session.initialRadius == nil {
            session.initialRadius = radius
            session.filteredRadius = radius
            session.smoothedRadius = radius
            session.lastTimestamp = effectiveTimestamp
            session.radiusHistory = [radius]
            sessionsByDeviceID[deviceID] = session
            return
        }

        guard
            let initialRadius = session.initialRadius,
            let previousFilteredRadius = session.filteredRadius,
            let previousSmoothedRadius = session.smoothedRadius,
            initialRadius > 0.0001
        else {
            return
        }

        let deltaTime = max(0, effectiveTimestamp - session.lastTimestamp)
        session.lastTimestamp = effectiveTimestamp

        let filteredRadius = previousFilteredRadius + (radius - previousFilteredRadius) * radiusFilterFactor
        session.filteredRadius = filteredRadius

        let newVelocity = deltaTime > 0 ? (filteredRadius - previousSmoothedRadius) / deltaTime : 0
        let newAcceleration = deltaTime > 0 ? (newVelocity - session.velocity) / deltaTime : 0

        if abs(newAcceleration) > accelerationThreshold {
            session.velocity = session.velocity * 0.5 + newVelocity * 0.5
        } else {
            session.velocity = newVelocity
        }

        if abs(session.velocity) < velocityChangeThreshold && deltaTime > 0 {
            session.smoothedRadius = previousSmoothedRadius
        } else {
            let ema1 = previousSmoothedRadius + (filteredRadius - previousSmoothedRadius) * demaAlpha
            let ema2 = previousSmoothedRadius + (ema1 - previousSmoothedRadius) * demaAlpha
            session.smoothedRadius = 2 * ema1 - ema2
        }

        session.radiusHistory.append(filteredRadius)
        if session.radiusHistory.count > historyWindowSize {
            session.radiusHistory.removeFirst()
        }

        let finalRadius: CGFloat
        if session.radiusHistory.count >= 3 {
            var weightedSum: CGFloat = 0
            var totalWeight: CGFloat = 0
            for (index, value) in session.radiusHistory.enumerated() {
                let w = CGFloat(index + 1)
                weightedSum += value * w
                totalWeight += w
            }
            finalRadius = totalWeight > 0 ? weightedSum / totalWeight : filteredRadius
        } else {
            finalRadius = session.smoothedRadius ?? filteredRadius
        }

        let radiusRatio = finalRadius / initialRadius
        if abs(radiusRatio - 1) < progressDeadZone {
            sessionsByDeviceID[deviceID] = session
            return
        }

        if radiusRatio < 1 {
            let pinchInProgress = max(0, min(1, (1 - radiusRatio) / (1 - pinchInRatioThreshold)))
            onProgress?(.pinchIn, pinchInProgress)
        } else if radiusRatio > 1 {
            let pinchOutProgress = max(0, min(1, (radiusRatio - 1) / (pinchOutRatioThreshold - 1)))
            onProgress?(.pinchOut, pinchOutProgress)
        }

        let recognitionNow = Date()
        guard recognitionNow.timeIntervalSince(lastRecognitionAt) >= triggerCooldown else {
            sessionsByDeviceID[deviceID] = session
            return
        }

        if radiusRatio <= pinchInRatioThreshold {
            lastRecognitionAt = recognitionNow
            resetTrackingBaseline(for: deviceID, to: finalRadius, timestamp: effectiveTimestamp)
            onPinchIn?()
            return
        }

        if radiusRatio >= pinchOutRatioThreshold {
            lastRecognitionAt = recognitionNow
            resetTrackingBaseline(for: deviceID, to: finalRadius, timestamp: effectiveTimestamp)
            onPinchOut?()
            return
        }

        sessionsByDeviceID[deviceID] = session
    }

    private func isSwipeGesture(touches: [FrameTouch]) -> Bool {
        guard touches.count >= Self.minimumTouchCount else { return false }

        let sorted = touches.map { atan2($0.vy, $0.vx) }.sorted()
        let n = sorted.count
        var maxGap: CGFloat = 0
        for i in 0..<n {
            var gap = sorted[(i + 1) % n] - sorted[i]
            if gap < 0 { gap += 2 * .pi }
            maxGap = max(maxGap, gap)
        }
        return (2 * .pi - maxGap) < swipeAngleThreshold
    }

    private func resetSession(for deviceID: UInt) {
        _ = Self.activeDeviceIDs.withLock { $0.remove(deviceID) }
        guard let session = sessionsByDeviceID.removeValue(forKey: deviceID) else { return }
        if session.initialRadius != nil {
            onGestureEnded?()
        }
    }

    private func resetTrackingBaseline(for deviceID: UInt, to radius: CGFloat, timestamp: Double) {
        var session = sessionsByDeviceID[deviceID] ?? PinchSession()
        session.initialRadius = radius
        session.filteredRadius = radius
        session.smoothedRadius = radius
        session.lastTimestamp = timestamp
        session.velocity = 0
        session.radiusHistory = [radius]
        sessionsByDeviceID[deviceID] = session
    }

    private func requestAccessibilityTrustIfNeeded() {
        guard !AXIsProcessTrusted() else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}

// MARK: - Leak-Free MultitouchSupport Wrapper

@MainActor
private final class MultitouchAPI {
    /// `MTDeviceCreateList` follows CoreFoundation's Create Rule (+1 retained).
    /// Typing the return value as `Unmanaged<CFArray>?` and taking retained ownership fixes the
    /// legacy 5-second memory leak!
    private typealias CreateListFunc = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterCallbackFunc = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    private typealias UnregisterCallbackFunc = @convention(c) (MTDeviceRef, MTContactCallback?) -> Void
    private typealias StartDeviceFunc = @convention(c) (MTDeviceRef, Int32) -> Int32
    private typealias StopDeviceFunc = @convention(c) (MTDeviceRef) -> Int32

    private let handle: UnsafeMutableRawPointer
    private let createList: CreateListFunc
    private let registerCallback: RegisterCallbackFunc
    private let unregisterCallback: UnregisterCallbackFunc?
    private let startDevice: StartDeviceFunc
    private let stopDevice: StopDeviceFunc?

    /// Retains the active `CFArray` of `MTDeviceRef` objects so pointers stay valid until replaced/stopped.
    private var retainedDeviceList: CFArray?
    private var devices: [MTDeviceRef] = []
    private var refreshTimer: Timer?

    init() throws {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW) else {
            throw MonitorError.libraryUnavailable
        }
        self.handle = handle

        guard
            let createList = MultitouchAPI.loadSymbol("MTDeviceCreateList", from: handle, as: CreateListFunc.self),
            let registerCallback = MultitouchAPI.loadSymbol("MTRegisterContactFrameCallback", from: handle, as: RegisterCallbackFunc.self),
            let startDevice = MultitouchAPI.loadSymbol("MTDeviceStart", from: handle, as: StartDeviceFunc.self)
        else {
            dlclose(handle)
            throw MonitorError.symbolMissing
        }

        self.createList = createList
        self.registerCallback = registerCallback
        self.unregisterCallback = MultitouchAPI.loadSymbol("MTUnregisterContactFrameCallback", from: handle, as: UnregisterCallbackFunc.self)
        self.startDevice = startDevice
        self.stopDevice = MultitouchAPI.loadSymbol("MTDeviceStop", from: handle, as: StopDeviceFunc.self)
    }

    deinit {
        dlclose(handle)
    }

    func start() throws {
        guard let list = createList()?.takeRetainedValue() else {
            throw MonitorError.deviceListUnavailable
        }

        let refs = extractDevices(from: list)
        guard !refs.isEmpty else {
            throw MonitorError.noTrackpadDevice
        }

        retainedDeviceList = list
        devices = refs

        for device in refs {
            registerCallback(device, GlobalPinchGestureMonitor.callback)
            _ = startDevice(device, 0)
        }

        startDeviceRefreshTimer()
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil

        let currentDevices = devices
        devices.removeAll()

        for device in currentDevices {
            unregisterCallback?(device, GlobalPinchGestureMonitor.callback)
            _ = stopDevice?(device)
        }

        // Release retained CFArray AFTER stopping devices and BEFORE deinit's dlclose.
        retainedDeviceList = nil
    }

    private func startDeviceRefreshTimer() {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 8.0, repeats: true) { [weak self] _ in
            guard let strongSelf = self else { return }
            Task { @MainActor in
                strongSelf.synchronizeDevices()
            }
        }
        timer.tolerance = 2.0
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func synchronizeDevices() {
        // Properly take retained ownership so ARC releases `newList` automatically when out of scope!
        guard let newList = createList()?.takeRetainedValue() else { return }
        let newRefs = extractDevices(from: newList)

        let oldSet = Set(devices.map { UInt(bitPattern: $0) })
        let newSet = Set(newRefs.map { UInt(bitPattern: $0) })

        // Fast path: unchanged device list — `newList` is cleanly released here with ZERO leak!
        guard oldSet != newSet else { return }

        let removedDevices = devices.filter { !newSet.contains(UInt(bitPattern: $0)) }
        for device in removedDevices {
            unregisterCallback?(device, GlobalPinchGestureMonitor.callback)
            _ = stopDevice?(device)
        }

        for device in newRefs where !oldSet.contains(UInt(bitPattern: device)) {
            registerCallback(device, GlobalPinchGestureMonitor.callback)
            _ = startDevice(device, 0)
        }

        devices = newRefs
        retainedDeviceList = newList
    }

    private func extractDevices(from list: CFArray) -> [MTDeviceRef] {
        let count = CFArrayGetCount(list)
        guard count > 0 else { return [] }
        var refs: [MTDeviceRef] = []
        refs.reserveCapacity(count)
        for index in 0..<count {
            if let value = CFArrayGetValueAtIndex(list, index) {
                refs.append(UnsafeMutableRawPointer(mutating: value))
            }
        }
        return refs
    }

    private static func loadSymbol<T>(_ name: String, from handle: UnsafeMutableRawPointer, as type: T.Type) -> T? {
        guard let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    enum MonitorError: Error {
        case libraryUnavailable
        case symbolMissing
        case deviceListUnavailable
        case noTrackpadDevice
    }
}
