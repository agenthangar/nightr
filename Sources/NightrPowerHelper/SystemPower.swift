import Foundation
import CoreFoundation
import Darwin
import IOKit
import NightrPowerProtocol

struct SystemPower: PowerBackend {
    func readDisabledSleep() throws -> Int {
        try PMSetSettings.sleepDisabled(in: pmset(["-g"]))
    }
    func readDisabledSleepForAcquisition() throws -> Int {
        try PMSetSettings.sleepDisabledForAcquisition(
            in: pmset(["-g"]), readRootDomainProperties: readRootDomainProperties
        )
    }
    func setDisabledSleep(_ disabled: Bool) throws { _ = try pmset(["-a", "disablesleep", disabled ? "1" : "0"]) }
    func batteryIsSafe(threshold: Int) throws -> Bool {
        try MacPowerSource().isSafe(threshold: threshold)
    }

    private func readRootDomainProperties() throws -> [String: Any] {
        guard let matching = IOServiceMatching("IOPMrootDomain") else { throw PowerError.externalChange }
        let root = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard root != 0 else { throw PowerError.externalChange }
        defer { IOObjectRelease(root) }

        // A single-property lookup cannot distinguish absence from an I/O error.
        var snapshot: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(root, &snapshot, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = snapshot?.takeRetainedValue(),
              CFGetTypeID(properties) == CFDictionaryGetTypeID(),
              let dictionary = properties as? [String: Any] else { throw PowerError.externalChange }
        return dictionary
    }
    private func pmset(_ arguments: [String]) throws -> String {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = arguments; process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        // Fixed pmset output is small; cap reading and bound every execution.
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        if done.wait(timeout: .now() + 5) == .timedOut { process.terminate(); usleep(100_000); if process.isRunning { kill(process.processIdentifier, SIGKILL) }; process.waitUntilExit(); throw PowerError.restoreFailed }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw PowerError.restoreFailed }
        return try PMSetSettings.completedOutput(from: pipe.fileHandleForReading)
    }
}
func continuousSeconds() -> TimeInterval {
    var timebase = mach_timebase_info_data_t(); mach_timebase_info(&timebase)
    return Double(mach_continuous_time()) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
}
