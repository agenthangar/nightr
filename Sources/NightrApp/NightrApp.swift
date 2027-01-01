#if os(macOS)
import SwiftUI
import AppKit
import NightrCore

@main struct NightrApp {
    @MainActor static func main() {
        if let refresh = DesktopServiceRefreshInvocation(arguments: CommandLine.arguments) {
            Task {
                do {
                    let budget = try refresh.budget(environment: ProcessInfo.processInfo.environment)
                    try await ServiceRefresh.runInstalled(budget: budget)
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                    exit(1)
                }
            }
            RunLoop.main.run()
            exit(1)
        }
        if let removal = DesktopServiceRemovalInvocation(arguments: CommandLine.arguments) {
            guard removal == .remove else {
                FileHandle.standardError.write(Data("Invalid Nightr service removal invocation.\n".utf8))
                exit(1)
            }
            ServiceRemoval.runCommand()
        }
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--render-presentations"), CommandLine.arguments.count > index + 1 {
            do { try NativePresentationRenderer.run(output: URL(fileURLWithPath: CommandLine.arguments[index + 1])); exit(0) }
            catch { FileHandle.standardError.write(Data("Offscreen rendering failed: \(error)\n".utf8)); exit(1) }
        }
        #endif
        if let setup = DesktopSetupInvocation(arguments: CommandLine.arguments) {
            DesktopSetup.runCommand(setup)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = NightrApplicationDelegate(model: AppModel())
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

#else
import Foundation
@main struct NightrApp { static func main() { print("Nightr requires macOS 13 or later.") } }
#endif
