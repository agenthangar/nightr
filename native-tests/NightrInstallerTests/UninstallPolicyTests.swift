import Foundation
import XCTest
@testable import NightrInstallProtocol

final class UninstallPolicyTests: XCTestCase {
    private let record = UninstallRecord(teamID: "ABCDEFGHIJ", version: "0.1.5", device: 5, inode: 12)
    private let requiredPaths = [
        "Applications/Nightr.app", "Applications/Nightr.app/Contents/MacOS/NightrApp",
        "usr/local/bin/nightr", "Library/PrivilegedHelperTools/ai.nightr.installguard"
    ]

    func testRemovalBindsConfirmedVersionAndOriginalPayload() throws {
        try record.validate(teamID: "ABCDEFGHIJ", version: "0.1.5")
        try record.confirm(arguments: ["0.1.5", "5", "12"])
        try record.authorizePayload(device: 5, inode: 12)
        for arguments in [[], ["0.1.5"], ["0.1.6", "5", "12"], ["0.1.5", "6", "12"],
                          ["0.1.5", "5", "13"], ["0.1.5", "05", "12"], ["0.1.5", "5", "12", "extra"]] {
            XCTAssertThrowsError(try record.confirm(arguments: arguments))
        }
        XCTAssertThrowsError(try record.authorizePayload(device: 5, inode: 13))
        XCTAssertThrowsError(try record.authorizePayload(device: 6, inode: 12))
        XCTAssertThrowsError(try record.validate(teamID: "KLMNOPQRST", version: "0.1.5"))
        XCTAssertThrowsError(try record.validate(teamID: "ABCDEFGHIJ", version: "0.1.4"))
    }

    func testPartialRemovalRetainsVnodeAndCannotReuseCompletedPayload() throws {
        var staged = record
        staged.staged = true
        var saved = try JSONDecoder().decode(UninstallRecord.self, from: JSONEncoder().encode(staged))
        try saved.authorizePayload(device: 5, inode: 12)
        saved.payloadRemoved = true
        try saved.validate(teamID: "ABCDEFGHIJ", version: "0.1.5")
        XCTAssertThrowsError(try saved.authorizePayload(device: 5, inode: 12))
        saved.staged = false
        XCTAssertThrowsError(try saved.validate(teamID: "ABCDEFGHIJ", version: "0.1.5"))
    }

    func testServiceAuthorizationIsShortLivedAndMatchesAnUnstagedPayload() throws {
        let owner = InstallOwner(pid: 129, uid: 501, processStartSeconds: 20, processStartMicroseconds: 1,
                                 bootID: "DBA9212E-3B85-42DC-B218-748C13507752")
        let authorization = UninstallServiceAuthorization(payload: record, owner: owner, issuedAt: 900, helperUnloaded: true)
        let saved = try JSONDecoder().decode(UninstallServiceAuthorization.self, from: JSONEncoder().encode(authorization))
        XCTAssertEqual(saved, authorization)
        try saved.validate(teamID: "ABCDEFGHIJ", version: "0.1.5", now: 901)
        XCTAssertThrowsError(try saved.validate(teamID: "ABCDEFGHIJ", version: "0.1.5", now: 120_000_000_901))
        XCTAssertThrowsError(try saved.validate(teamID: "ABCDEFGHIJ", version: "0.1.5", now: 899))
        XCTAssertThrowsError(try saved.validate(teamID: "ABCDEFGHIJ", version: "0.1.6", now: 901))
        var staged = record
        staged.staged = true
        let interrupted = UninstallServiceAuthorization(payload: staged, owner: owner, issuedAt: 900, helperUnloaded: false)
        XCTAssertThrowsError(try interrupted.validate(teamID: "ABCDEFGHIJ", version: "0.1.5", now: 901))
    }

    func testPublishedRemovalNeedsBothLiveClaimsBeforeItCanBeResumed() throws {
        let owner = InstallOwner(pid: 129, uid: 501, processStartSeconds: 20, processStartMicroseconds: 1,
                                 bootID: "DBA9212E-3B85-42DC-B218-748C13507752")
        let other = InstallOwner(pid: 129, uid: 501, processStartSeconds: 21, processStartMicroseconds: 1,
                                 bootID: owner.bootID)
        let authorization = UninstallServiceAuthorization(payload: record, owner: owner, issuedAt: 900, helperUnloaded: true)
        var transaction = UninstallTransaction(authorization)
        for claims: (InstallOwner?, InstallOwner?, Bool) in [(nil, owner, true), (owner, nil, true),
                                                            (other, owner, true), (owner, other, true), (owner, owner, false)] {
            XCTAssertThrowsError(try transaction.authorizePublished(using: authorization, updateOwner: claims.0,
                controllerOwner: claims.1, controllerExclusive: claims.2, now: 901))
            XCTAssertFalse(transaction.authorized)
        }
        let replacement = UninstallServiceAuthorization(payload: record, owner: owner, issuedAt: 900, helperUnloaded: true)
        XCTAssertThrowsError(try transaction.authorizePublished(using: replacement, updateOwner: owner,
            controllerOwner: owner, controllerExclusive: true, now: 901))
        XCTAssertThrowsError(try transaction.authorizePublished(using: authorization, updateOwner: owner,
            controllerOwner: owner, controllerExclusive: true, now: 120_000_000_901))
        var interrupted = transaction
        interrupted.payload.staged = true
        XCTAssertThrowsError(try interrupted.validate(teamID: record.teamID, version: record.version))
        try transaction.authorizePublished(using: authorization, updateOwner: owner,
            controllerOwner: owner, controllerExclusive: true, now: 901)
        transaction.payload.staged = true
        let saved = try JSONDecoder().decode(UninstallTransaction.self, from: JSONEncoder().encode(transaction))
        try saved.validate(teamID: record.teamID, version: record.version)
        XCTAssertTrue(saved.authorized)
        XCTAssertThrowsError(try saved.payload.authorizePayload(device: record.device, inode: record.inode + 1))
        XCTAssertThrowsError(try transaction.authorizePublished(using: authorization, updateOwner: owner,
            controllerOwner: owner, controllerExclusive: true, now: 902))
    }

    func testHelperAbsenceRequiresAnAuthoritativeSystemDomainResult() throws {
        let missing = Data("Bad request.\nCould not find service \"ai.nightr.powerhelper\" in domain for system\n".utf8)
        XCTAssertTrue(try UninstallHelperProof.unloaded(exitStatus: 113, output: missing))
        XCTAssertFalse(try UninstallHelperProof.unloaded(exitStatus: 0, output: Data("system/ai.nightr.powerhelper = {\n}".utf8)))
        for message in ["Access denied.", "", "Could not find service \"ai.nightr.powerhelper\" in domain for gui/501",
                        "Could not find service \"unrelated\" in domain for system"] {
            XCTAssertThrowsError(try UninstallHelperProof.unloaded(exitStatus: 1, output: Data(message.utf8)))
        }
        XCTAssertThrowsError(try UninstallHelperProof.unloaded(exitStatus: 0, output: missing))
    }

    func testReceiptMustIdentifyTheMatchingPackageAtTheRootVolume() throws {
        let receipt = ["pkgid": "ai.nightr.package", "pkg-version": "0.1.5", "volume": "/", "install-location": ""]
        func encode(_ info: [String: String]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        }
        try UninstallReceipt.validateMetadata(encode(receipt), version: "0.1.5")
        for (key, value) in [("pkgid", "ai.other.package"), ("pkg-version", "0.1.6"), ("volume", "/Volumes/Other"),
                             ("install-location", "/Users/Other")] {
            var wrong = receipt
            wrong[key] = value
            XCTAssertThrowsError(try UninstallReceipt.validateMetadata(encode(wrong), version: "0.1.5"))
        }
    }

    func testReceiptRejectsUnexpectedAndNoncanonicalPayloadPaths() throws {
        for path in requiredPaths + ["Applications", "Applications/Nightr.app/Contents/MacOS/nightr-native"] {
            try UninstallReceipt.validate(path: path)
        }
        for path in ["", "Applications/Nightr.app/../Other.app", "/Applications/Nightr.app", "Applications/Other.app",
                     "usr/local/bin/nosleep", "Library/LaunchDaemons/other.plist", "Applications/Nightr.app/./Contents",
                     "Applications/Nightr.app//Contents", "Applications/Nightr.app/Contents/\u{0}extra"] {
            XCTAssertThrowsError(try UninstallReceipt.validate(path: path))
        }
    }

    private func checkListing(_ paths: [String]) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try paths.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        child.arguments = [url.path]
        try UninstallReceipt.validateListing(from: child)
    }

    func testLargeBundledRuntimeReceiptValidatesTheLastPath() throws {
        let modules = (0..<5000).map { "Applications/Nightr.app/Contents/Resources/runtime/lib/python3.13/module_\($0).py" }
        let paths = requiredPaths + modules
        XCTAssertGreaterThan(paths.joined(separator: "\n").utf8.count, 376_343)
        try checkListing(paths)
        XCTAssertThrowsError(try checkListing(paths + ["/Applications/Unrelated.app"]))
    }

    func testReceiptRejectsMissingRequiredPathsEmptyOutputAndUnboundedLines() {
        XCTAssertThrowsError(try checkListing(Array(requiredPaths.dropLast())))
        XCTAssertThrowsError(try checkListing([]))
        XCTAssertThrowsError(try checkListing(requiredPaths + ["Applications/Nightr.app/" + String(repeating: "x", count: 4096)]))
    }

    func testWritablePrefixPreservesItsLinkAndRejectsForeignOrSymlinkedEntries() throws {
        let manager = FileManager.default
        #if canImport(Darwin)
        let temporary = URL(fileURLWithPath: "/private/tmp")
        #else
        let temporary = URL(fileURLWithPath: "/tmp")
        #endif
        let root = temporary.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let command = root.appendingPathComponent("nightr").path
        let target = "/Applications/Nightr.app/Contents/MacOS/nightr"
        XCTAssertFalse(try FixedCommandLink.canUnlinkAsRoot(atPath: command, canonicalTarget: target))
        try manager.createSymbolicLink(atPath: command, withDestinationPath: target)
        XCTAssertFalse(try FixedCommandLink.canUnlinkAsRoot(atPath: command, canonicalTarget: target))
        XCTAssertThrowsError(try FixedCommandLink.canUnlinkAsRoot(atPath: command, canonicalTarget: "/other"))
        let alias = root.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try FixedCommandLink.canUnlinkAsRoot(atPath: alias.appendingPathComponent("nightr").path, canonicalTarget: target))
    }
}
