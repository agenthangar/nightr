// Read-only observer for check_upgrade.py. Do not capture window contents,
// titles, unrelated process metadata or user activity in the acceptance report.
import AppKit
import Security

func signedApp(_ pid: pid_t, hash: String) -> NSRunningApplication? {
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)]
    var code: SecCode?
    var image: SecStaticCode?
    var info: CFDictionary?
    guard let app = NSRunningApplication(processIdentifier: pid),
          app.bundleURL?.path == "/Applications/Nightr.app",
          app.executableURL?.path == "/Applications/Nightr.app/Contents/MacOS/NightrApp",
          app.bundleIdentifier == "ai.nightr.app", !app.isTerminated,
          SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess, let code,
          SecCodeCheckValidity(code, [], nil) == errSecSuccess,
          SecCodeCopyStaticCode(code, [], &image) == errSecSuccess, let image,
          SecCodeCopySigningInformation(image, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let data = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
          data.map({ String(format: "%02x", $0) }).joined() == hash else { return nil }
    return app
}

func visibleWindow(_ pid: pid_t) -> Bool {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return false }
    return windows.contains { entry in
        guard entry[kCGWindowOwnerPID as String] as? pid_t == pid,
              let bounds = entry[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
        // Require an actual window, not just the status item's tiny backing surface.
        return frame.width >= 300 && frame.height >= 200 && (entry[kCGWindowAlpha as String] as? Double ?? 0) > 0
    }
}

let args = CommandLine.arguments
guard (3...4).contains(args.count), let owner = pid_t(args[2]),
      signedApp(owner, hash: args[1]) != nil else { exit(1) }
if args.count == 4 {
    guard let menu = pid_t(args[3]), menu != owner else { exit(1) }
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while ContinuousClock.now < deadline {
        if let app = signedApp(menu, hash: args[1]), app.activationPolicy == .accessory,
           app.isFinishedLaunching, visibleWindow(menu) { exit(0) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    exit(1)
}
