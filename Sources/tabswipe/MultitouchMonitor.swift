import CoreFoundation
import Darwin
import Foundation
import TabSwipeCore

/// Reads raw trackpad touch frames directly from Apple's `MultitouchSupport.framework`
/// via `dlopen`/`dlsym`, bypassing AppKit's `NSEvent(cgEvent:)` touch cache (which can go
/// stale after sleep/wake or screen lock in headless `.prohibited` daemons).
///
/// Devices are started only while a supported browser is focused so there is 0% CPU overhead
/// in all other applications.
final class MultitouchMonitor {
    struct MTPoint {
        var x: Float
        var y: Float
    }

    struct MTVector {
        var position: MTPoint
        var velocity: MTPoint
    }

    struct MTTouch {
        var frame: Int32
        var timestamp: Double
        var identifier: Int32
        var state: Int32
        var fingerID: Int32
        var handID: Int32
        var normalizedVector: MTVector
        var size: Float
        var zero1: Int32
        var angle: Float
        var majorAxis: Float
        var minorAxis: Float
        var absoluteVector: MTVector
        var zero2: Int32
        var zero3: Int32
        var zDensity: Float
    }

    private typealias ContactCallbackFn = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeRawPointer?,
        Int32,
        Double,
        Int32,
        UnsafeMutableRawPointer?
    ) -> Int32

    private typealias DeviceCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias RegisterCallbackFn = @convention(c) (
        UnsafeMutableRawPointer,
        ContactCallbackFn,
        UnsafeMutableRawPointer?
    ) -> UInt8
    private typealias UnregisterCallbackFn = @convention(c) (
        UnsafeMutableRawPointer,
        ContactCallbackFn
    ) -> UInt8
    private typealias DeviceStartFn = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
    private typealias DeviceStopFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias DeviceGetFamilyIDFn = @convention(c) (
        UnsafeMutableRawPointer,
        UnsafeMutablePointer<Int32>
    ) -> Int32

    private static let magicMouseFamilyIDs: Set<Int32> = [112, 113]
    private static let makeTouchState: Int32 = 3
    private static let touchingState: Int32 = 4

    private let onTouches: ([TouchPoint]) -> Void
    private let onLog: ((String) -> Void)?

    private var frameworkHandle: UnsafeMutableRawPointer?
    private var mtCreateList: DeviceCreateListFn?
    private var mtRegisterCallback: RegisterCallbackFn?
    private var mtUnregisterCallback: UnregisterCallbackFn?
    private var mtDeviceStart: DeviceStartFn?
    private var mtDeviceStop: DeviceStopFn?
    private var mtDeviceGetFamilyID: DeviceGetFamilyIDFn?

    private(set) var isAvailable = false

    private let deviceLock = NSLock()
    private var startedDevices: [UnsafeMutableRawPointer] = []
    private var activeDevice: UnsafeMutableRawPointer?

    init(
        onLog: ((String) -> Void)? = nil,
        onTouches: @escaping ([TouchPoint]) -> Void
    ) {
        self.onLog = onLog
        self.onTouches = onTouches
        loadFramework()
    }

    deinit {
        stop()
        if let handle = frameworkHandle {
            dlclose(handle)
        }
    }

    /// Enumerates connected trackpads, registers the contact frame callback, and starts streaming.
    /// Returns `true` if at least one trackpad device was started.
    @discardableResult
    func start() -> Bool {
        stop()

        guard isAvailable,
              let createList = mtCreateList,
              let registerCallback = mtRegisterCallback,
              let deviceStart = mtDeviceStart,
              let list = createList()?.takeRetainedValue()
        else {
            return false
        }

        let count = CFArrayGetCount(list)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var started: [UnsafeMutableRawPointer] = []

        for index in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(list, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: rawPtr)

            if let getFamilyID = mtDeviceGetFamilyID {
                var familyID: Int32 = 0
                if getFamilyID(device, &familyID) == 0, Self.magicMouseFamilyIDs.contains(familyID) {
                    continue
                }
            }

            _ = Unmanaged<AnyObject>.fromOpaque(device).retain()
            let registered = registerCallback(device, Self.contactCallback, refcon)
            if registered != 0, deviceStart(device, 0) == 0 {
                started.append(device)
            } else {
                if registered != 0 {
                    _ = mtUnregisterCallback?(device, Self.contactCallback)
                }
                Unmanaged<AnyObject>.fromOpaque(device).release()
            }
        }

        deviceLock.lock()
        startedDevices = started
        activeDevice = nil
        deviceLock.unlock()

        return !started.isEmpty
    }

    /// Unregisters callbacks and stops all started trackpad devices.
    func stop() {
        deviceLock.lock()
        let devices = startedDevices
        startedDevices.removeAll()
        activeDevice = nil
        deviceLock.unlock()

        guard !devices.isEmpty else { return }

        for device in devices {
            _ = mtUnregisterCallback?(device, Self.contactCallback)
            _ = mtDeviceStop?(device)
            Unmanaged<AnyObject>.fromOpaque(device).release()
        }
    }

    private func loadFramework() {
        guard MemoryLayout<MTTouch>.stride == 96 else {
            onLog?("MultitouchSupport MTTouch stride mismatch (\(MemoryLayout<MTTouch>.stride)); falling back to NSEvent.")
            return
        }

        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_LAZY) else {
            onLog?("Failed to load MultitouchSupport.framework; falling back to NSEvent.")
            return
        }

        guard let createListSym = dlsym(handle, "MTDeviceCreateList"),
              let registerSym = dlsym(handle, "MTRegisterContactFrameCallbackWithRefcon"),
              let unregisterSym = dlsym(handle, "MTUnregisterContactFrameCallback"),
              let startSym = dlsym(handle, "MTDeviceStart"),
              let stopSym = dlsym(handle, "MTDeviceStop")
        else {
            dlclose(handle)
            onLog?("Missing MultitouchSupport touch symbols; falling back to NSEvent.")
            return
        }

        frameworkHandle = handle
        mtCreateList = unsafeBitCast(createListSym, to: DeviceCreateListFn.self)
        mtRegisterCallback = unsafeBitCast(registerSym, to: RegisterCallbackFn.self)
        mtUnregisterCallback = unsafeBitCast(unregisterSym, to: UnregisterCallbackFn.self)
        mtDeviceStart = unsafeBitCast(startSym, to: DeviceStartFn.self)
        mtDeviceStop = unsafeBitCast(stopSym, to: DeviceStopFn.self)
        if let familySym = dlsym(handle, "MTDeviceGetFamilyID") {
            mtDeviceGetFamilyID = unsafeBitCast(familySym, to: DeviceGetFamilyIDFn.self)
        }
        isAvailable = true
    }

    private static let contactCallback: ContactCallbackFn = { device, rawTouches, numTouches, _, _, refcon in
        guard let refcon = refcon else { return 0 }
        let monitor = Unmanaged<MultitouchMonitor>.fromOpaque(refcon).takeUnretainedValue()
        let touches = rawTouches?.assumingMemoryBound(to: MTTouch.self)
        monitor.handleFrame(device: device, touches: touches, numTouches: numTouches)
        return 0
    }

    private func handleFrame(
        device: UnsafeMutableRawPointer?,
        touches: UnsafePointer<MTTouch>?,
        numTouches: Int32
    ) {
        var touchingPoints: [TouchPoint] = []
        if let touches = touches, numTouches > 0 {
            let count = Int(numTouches)
            touchingPoints.reserveCapacity(count)
            for i in 0..<count {
                let touch = touches[i]
                if touch.state == Self.makeTouchState || touch.state == Self.touchingState {
                    touchingPoints.append(
                        TouchPoint(
                            x: Double(touch.normalizedVector.position.x),
                            y: Double(touch.normalizedVector.position.y)
                        )
                    )
                }
            }
        }

        // Lock onto whichever trackpad initiates a touch sequence until all fingers lift so
        // resting a hand on a secondary trackpad cannot reset an active 3-finger swipe.
        deviceLock.lock()
        if let currentActive = activeDevice {
            if currentActive != device {
                deviceLock.unlock()
                return
            }
            if touchingPoints.isEmpty {
                activeDevice = nil
            }
        } else {
            if touchingPoints.isEmpty {
                deviceLock.unlock()
                return
            }
            activeDevice = device
        }
        deviceLock.unlock()

        onTouches(touchingPoints)
    }
}
