#if os(macOS)
import Foundation
import IOKit.ps

/// One interpretation of a single IOKit snapshot for the controller and helper.
/// Unknown source, unknown charge and affirmative external power are distinct.
public struct MacPowerSource: Sendable {
    public private(set) var onBattery: Bool?
    public private(set) var percent: Int?

    public init() {
        self.init(snapshot: IOPSCopyPowerSourcesInfo()?.takeRetainedValue())
    }

    init(snapshot: CFTypeRef?) {
        guard let snapshot,
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            self.init(descriptions: [], provider: nil)
            return
        }
        let descriptions = sources.map { IOPSGetPowerSourceDescription(snapshot, $0)?.takeUnretainedValue() as? [String: Any] }
        let provider = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
        self.init(descriptions: descriptions, provider: provider)
    }

    init(descriptions: [[String: Any]?], provider: String?) {
        var battery: [String: Any]?
        for entry in descriptions {
            guard let description = entry, let type = description[kIOPSTypeKey] as? String else { return }
            if type == kIOPSUPSType { continue }
            guard type == kIOPSInternalBatteryType, battery == nil else { return }
            battery = description
        }
        guard let battery else {
            // A battery-less desktop is safe on confirmed external power.
            // An empty list alone is not evidence of AC during a transition.
            switch provider {
            case kIOPMACPowerKey, kIOPMUPSPowerKey: onBattery = false
            case kIOPMBatteryPowerKey: onBattery = true
            default: break
            }
            return
        }
        switch battery[kIOPSPowerSourceStateKey] as? String {
        case kIOPSACPowerValue where provider != kIOPMBatteryPowerKey: onBattery = false
        case kIOPSBatteryPowerValue where provider != kIOPMACPowerKey && provider != kIOPMUPSPowerKey: onBattery = true
        default: return
        }
        // A bridged CFBoolean can cast to Int, but isn't a capacity.
        func capacity(_ key: String) -> Int? {
            guard let number = battery[key] as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID() else { return nil }
            return number as? Int
        }
        guard let current = capacity(kIOPSCurrentCapacityKey), let total = capacity(kIOPSMaxCapacityKey),
              total > 0, total <= Int.max / 100, (0...total).contains(current) else { return }
        percent = current * 100 / total
    }

    public func isSafe(threshold: Int) throws -> Bool {
        guard let onBattery else { throw PowerError.unsafeBattery }
        guard onBattery else { return true }
        guard let percent else { throw PowerError.unsafeBattery }
        return percent >= threshold
    }
}
#endif
