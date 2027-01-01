#if os(macOS)
import Foundation
import CoreFoundation
import CoreGraphics
import ColorSync
import Darwin
import NightrController
import NightrCore

protocol DisplayBrightnessBackend {
    func read() throws -> DisplayRestoration
    func set(_ brightness: Float, on displayID: UUID) throws
}

enum DisplayBrightnessError: Error {
    case panelOffline
}

// The caller must hold exclusive controller ownership for dim and restore.
final class DisplayActions {
    private enum DimState {
        case inactive, applied, awaitingPanel
        case awaitingInitialDim(Settings, ProtectionAuthorization)
    }
    private static let dimmedBrightness: Float = 0
    private let directory: URL
    private let brightness: any DisplayBrightnessBackend
    private var login: UnsafeMutableRawPointer?
    private var dimState = DimState.inactive

    convenience init(directory: URL = NightrPaths.runtime) {
        self.init(directory: directory, brightness: SystemDisplayBrightness())
        login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY)
    }

    init(directory: URL, brightness: any DisplayBrightnessBackend) {
        self.directory = directory
        self.brightness = brightness
    }

    deinit { if let login { dlclose(login) } }

    func lock() throws {
        guard let login, let symbol = dlsym(login, "SACLockScreenImmediate") else { throw ProtectionFailure.setup }
        typealias Lock = @convention(c) () -> Void
        unsafeBitCast(symbol, to: Lock.self)()
    }

    func applyPolicy(
        settings: Settings, lidClosed: Bool, authorization: ProtectionAuthorization,
        onlyIfDeferred: Bool = false, setDisplayAssertion: (Bool) throws -> Void, sleepDisplay: () throws -> Void
    ) throws {
        let shouldDim = lidClosed && settings.dim
        let continuingDim: Bool
        switch dimState {
        case .awaitingInitialDim(let policy, let owner):
            try authorization.check()
            if shouldDim, owner === authorization, settings == policy {
                // The assertion and lock already ran. Only the brightness write
                // is pending, and only this policy can finish it.
                if onlyIfDeferred { try applyInitialDim(settings, authorization: authorization) }
                return
            }
            dimState = .inactive
            fallthrough
        case .inactive:
            guard !onlyIfDeferred else { return }
            continuingDim = false
        case .applied:
            guard !onlyIfDeferred else { return }
            fallthrough
        case .awaitingPanel:
            continuingDim = shouldDim
        }
        try authorization.check()
        // Settle the brightness record before any new assertion, lock or sleep.
        if !shouldDim || continuingDim {
            guard try settleDimming(authorization: authorization, keepDimmed: continuingDim) else { return }
        }
        try authorization.check()
        try setDisplayAssertion(!lidClosed || settings.displayOn || shouldDim)

        guard lidClosed else { return }
        try authorization.check()
        if settings.lock { try lock() }
        try authorization.check()
        if shouldDim {
            // An already applied Dim holds its record at zero, and leaves any
            // manual change alone until a new Dim policy is actually needed.
            if continuingDim { dimState = .applied }
            else { try applyInitialDim(settings, authorization: authorization) }
        } else if !settings.displayOn { try sleepDisplay() }
    }

    private func applyInitialDim(_ settings: Settings, authorization: ProtectionAuthorization) throws {
        do {
            dimState = try dimEntry(authorization: authorization) ? .applied : .awaitingInitialDim(settings, authorization)
        } catch DisplayBrightnessError.panelOffline {
            // An existing obligation or an attempted write is never an initial deferral.
            throw ProtectionFailure.setup
        }
    }

    func dim(authorization: ProtectionAuthorization? = nil) throws {
        guard try dimEntry(authorization: authorization) else { throw DisplayBrightnessError.panelOffline }
    }

    /// Returns false only when an initial dim was deferred because the panel is
    /// offline and there is no outstanding restoration record.
    private func dimEntry(authorization: ProtectionAuthorization?) throws -> Bool {
        try authorization?.check()
        let pending = try DisplayRestorationStore.load(directory: directory)
        try authorization?.check()
        let current: DisplayRestoration
        do { current = try readBrightness() }
        catch DisplayBrightnessError.panelOffline {
            try authorization?.check()
            guard pending == nil else { throw DisplayBrightnessError.panelOffline }
            return false
        }
        try authorization?.check()
        if let pending {
            guard pending.displayID == current.displayID, Self.validBrightness(pending.brightness),
                  current.brightness == Self.dimmedBrightness else { throw ProtectionFailure.setup }
            return true
        }
        guard current.brightness != Self.dimmedBrightness else { return true }

        // Observe again before creating the record. If the level is moving, the
        // second nonzero observation is the one that must be restored. If the
        // user selected zero, there is no dim write and therefore no journal.
        let beforeWrite: DisplayRestoration
        do { beforeWrite = try readBrightness() }
        catch DisplayBrightnessError.panelOffline {
            try authorization?.check()
            return false
        }
        guard beforeWrite.displayID == current.displayID else { throw ProtectionFailure.setup }
        try authorization?.check()
        if beforeWrite.brightness == Self.dimmedBrightness { return true }

        try DisplayRestorationStore.save(beforeWrite, directory: directory)
        try authorization?.check()
        try brightness.set(Self.dimmedBrightness, on: beforeWrite.displayID)
        try authorization?.check()
        return true
    }

    private enum LocalRestoration { case complete, panelOffline, failed }
    private var localRestoration = LocalRestoration.complete
    private var deferredBrightness: DisplayRestoration?
    var restorationPending: Bool { localRestoration != .complete }

    /// Capture the local result without interrupting release of the power lease.
    /// Only an offline initial read can wait for the panel. A subsequent offline
    /// read cannot downgrade a failed write, readback or assertion release.
    @discardableResult func restore(assertionsReleased: Bool = true) -> Bool {
        dimState = .inactive
        switch try? settleDimming(authorization: nil) {
        case true? where assertionsReleased:
            localRestoration = .complete
        case false? where assertionsReleased && localRestoration != .failed:
            localRestoration = .panelOffline
        default:
            localRestoration = .failed
        }
        return !restorationPending
    }

    func requireRestored() throws {
        switch localRestoration {
        case .complete: return
        case .panelOffline: throw DisplayRestorationDeferred()
        case .failed: throw ProtectionFailure.localRestoration
        }
    }

    func retryBeforeAcquiring(assertionsReleased: Bool) throws {
        guard restorationPending else { return }
        guard assertionsReleased else { throw ProtectionFailure.localRestoration }
        restore()
        try requireRestored()
    }

    private func settleDimming(authorization: ProtectionAuthorization?, keepDimmed: Bool = false) throws -> Bool {
        do {
            let pending = try DisplayRestorationStore.load(directory: directory)
            if let deferredBrightness, pending != deferredBrightness {
                // This owner saw the record before docking. Its disappearance
                // or replacement while offline cannot certify restoration.
                throw ProtectionFailure.localRestoration
            }
            guard let pending else {
                dimState = .inactive
                return true
            }
            let current: DisplayRestoration
            do { current = try readBrightness() }
            catch DisplayBrightnessError.panelOffline {
                deferredBrightness = pending
                if let authorization {
                    if case .inactive = dimState { throw ProtectionFailure.localRestoration }
                    try authorization.check()
                    dimState = .awaitingPanel
                }
                return false
            }
            guard current.displayID == pending.displayID else { throw ProtectionFailure.localRestoration }
            try authorization?.check()

            // A nonzero level may be a user change or an earlier restore whose
            // journal cleanup failed. Either way, leave the observed level alone.
            if current.brightness == Self.dimmedBrightness, pending.brightness != current.brightness {
                if keepDimmed { return true }
                try brightness.set(pending.brightness, on: pending.displayID)
                // Once written, verify and settle even if the policy was revoked.
                // An offline result at verification is still a failed verification.
                let verified = try readBrightness()
                // The normalized value can round when macOS converts through the panel's brightness scale.
                guard verified.displayID == pending.displayID, verified.brightness > Self.dimmedBrightness,
                      abs(verified.brightness - pending.brightness) <= Float.ulpOfOne else {
                    throw ProtectionFailure.localRestoration
                }
            }

            deferredBrightness = nil
            if let remaining = try DisplayRestorationStore.load(directory: directory) {
                guard remaining == pending else { throw ProtectionFailure.localRestoration }
                try DisplayRestorationStore.clear(directory: directory)
            }
            dimState = .inactive
            return true
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw ProtectionFailure.localRestoration
        }
    }

    private func readBrightness() throws -> DisplayRestoration {
        let current = try brightness.read()
        guard Self.validBrightness(current.brightness) else { throw ProtectionFailure.setup }
        return current
    }

    private static func validBrightness(_ brightness: Float) -> Bool {
        brightness.isFinite && (0...1).contains(brightness)
    }
}

// These fixed system symbols preserve the extracted lock/dim behavior and
// are optional macOS compatibility facilities.
private final class SystemDisplayBrightness: DisplayBrightnessBackend {
    private let display = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)

    deinit { if let display { dlclose(display) } }

    func read() throws -> DisplayRestoration {
        guard let display, let get = dlsym(display, "DisplayServicesGetBrightness") else { throw ProtectionFailure.setup }
        typealias Get = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
        let (directID, displayID) = try builtInDisplay()
        var brightness: Float = .nan
        guard unsafeBitCast(get, to: Get.self)(directID, &brightness) == 0 else { throw ProtectionFailure.setup }
        return DisplayRestoration(displayID: displayID, brightness: brightness)
    }

    func set(_ brightness: Float, on displayID: UUID) throws {
        guard let display, let set = dlsym(display, "DisplayServicesSetBrightness") else { throw ProtectionFailure.setup }
        typealias Set = @convention(c) (UInt32, Float) -> Int32
        let (directID, currentDisplayID) = try builtInDisplay()
        guard currentDisplayID == displayID, unsafeBitCast(set, to: Set.self)(directID, brightness) == 0 else {
            throw ProtectionFailure.setup
        }
    }

    private func builtInDisplay() throws -> (CGDirectDisplayID, UUID) {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count < UInt32.max else {
            throw ProtectionFailure.setup
        }
        let capacity = count + 1
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
        guard CGGetOnlineDisplayList(capacity, &ids, &count) == .success else { throw ProtectionFailure.setup }
        guard let directID = ids.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }) else {
            // A full buffer may have omitted displays after a topology change.
            guard count < capacity else { throw ProtectionFailure.setup }
            throw DisplayBrightnessError.panelOffline
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(directID)?.takeRetainedValue(),
              let uuidString = CFUUIDCreateString(nil, uuid),
              let displayID = UUID(uuidString: uuidString as String) else { throw ProtectionFailure.setup }
        return (directID, displayID)
    }
}
#endif
