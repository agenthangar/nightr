#if os(macOS)
import XCTest
import AppKit
import NightrCore
@testable import NightrApp

/// Offscreen only: no visible windows, AppModel, user store, controller, credentials or
/// services. The interactive macOS desktop test gate remains unchanged.
final class PresentationTests: XCTestCase {
    func testHotspotModeReflectsOnlyRecognizedSystemPreferences() {
        XCTAssertEqual(HotspotJoinMode(preference: "Automatic", supportsAutomatic: true).symbol, "checkmark.square.fill")
        XCTAssertEqual(HotspotJoinMode(preference: "Automatic", supportsAutomatic: false), .unknown)
        XCTAssertEqual(HotspotJoinMode(preference: "AskToJoin", supportsAutomatic: true), .ask)
        XCTAssertEqual(HotspotJoinMode(preference: "Never", supportsAutomatic: true), .never)
        for value: Any? in [nil, 1, "Unexpected"] {
            XCTAssertEqual(HotspotJoinMode(preference: value, supportsAutomatic: true), .unknown)
        }
    }

    @MainActor func testApprovedArtworkIsIntrinsicTemplate() {
        XCTAssertEqual(MoonSparkArtwork.menuImage.size, NSSize(width: 19, height: 19))
        XCTAssertTrue(MoonSparkArtwork.menuImage.isTemplate)
        XCTAssertTrue(MoonSparkArtwork.activeMenuImage.isTemplate)
        XCTAssertEqual(MoonSparkArtwork.activeMenuImage.size, MoonSparkArtwork.menuImage.size)
        XCTAssertNotEqual(MoonSparkArtwork.activeMenuImage.tiffRepresentation, MoonSparkArtwork.menuImage.tiffRepresentation)
    }
    @MainActor func testMenuArtworkTracksAnActualHoldRatherThanEnabledIntent() {
        var state = ControllerState()
        state.desiredEnabled = true
        let engine = MonitorEngine(state: state)
        let pending = GUIProtectionSummary(status: ControllerStatus(engine: engine, holding: false))
        let active = GUIProtectionSummary(status: ControllerStatus(engine: engine, holding: true))
        XCTAssertTrue(MoonSparkArtwork.menuImage(for: pending) === MoonSparkArtwork.menuImage)
        XCTAssertTrue(MoonSparkArtwork.menuImage(for: active) === MoonSparkArtwork.activeMenuImage)
    }
    #if DEBUG
    @MainActor func testActualNativeViewsRenderWithSyntheticData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nightr-presentations-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try NativePresentationRenderer.run(output: directory)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }
        let states = ["settings-general", "settings-protection", "settings-connectivity", "settings-advanced",
                      "settings-protection-bottom", "settings-connectivity-bottom", "settings-advanced-bottom",
                       "settings-force-recovery", "settings-acquire-timeout", "settings-login-removal",
                       "model-generating", "model-idle", "popover-off", "popover-on",
                      "popover-paused", "popover-recovering", "popover-ownership", "popover-crash-limit",
                       "popover-login-opt-out", "popover-acquire-timeout", "popover-error", "popover-checking", "popover-approval",
                      "popover-helper-failed", "popover-helper-missing", "popover-helper-blocked",
                      "popover-helper-unreachable", "popover-helper-outdated", "guided-helper-approval", "guided-helper-ready",
                      "guided-helper-outdated", "guided-helper-unreachable"]
        XCTAssertEqual(Set(files), Set(states.flatMap { ["\($0)-light.png", "\($0)-dark.png"] }))
    }
    #endif
}
#endif
