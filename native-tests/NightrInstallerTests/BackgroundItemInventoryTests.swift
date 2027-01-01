import Foundation
import NightrInstallProtocol
import XCTest

final class BackgroundItemInventoryTests: XCTestCase {
    private let all = Set(UninstallServiceKind.allCases)
    private let disabled = "[disabled, allowed, visible, notified] (0xa)"

    func testFreshInventoryCoversCompositeRootAndOwnerSections() throws {
        let developer = Record(embedded: ["16.com.example.synchronizer"])
        let daemon = Record(type: "legacy daemon (0x10010)", identifier: "16.com.example.synchronizer",
                            url: "file:///Library/LaunchDaemons/com.example.synchronizer.plist",
                            executable: "/Library/PrivilegedHelperTools/com.example.synchronizer",
                            parent: "Example Developer")
        let app = Record(name: "Example Café", type: "app (0x2)", identifier: "2.com.example.app",
                         url: "file:///Applications/Example%20Caf%C3%A9.app/", team: "ABCDE12345",
                         bundle: "com.example.app", embedded: ["4.ABCDE12345.com.example.login", "2048.com.example.preview"])
        let login = Record(type: "login item (0x4)", identifier: "4.ABCDE12345.com.example.login",
                           url: "Contents/Library/LoginItems/Example.app", parent: "2.com.example.app")
        let preview = Record(type: "quicklook (0x800)", identifier: "2048.com.example.preview",
                             url: "Contents/PlugIns/Example.appex", parent: "2.com.example.app")
        let inventory = section(-2, [developer, daemon, daemon, daemon, daemon, daemon])
            + section(0, [Record(), daemon, daemon, daemon, daemon, daemon])
            + section(501, [Record(), app, login, preview, login, preview])

        XCTAssertEqual(try absent(inventory), all)
    }

    func testExactIdentifiersWithAndWithoutApplePrefixesAreServiceScoped() throws {
        let candidates: [(Record, UninstallServiceKind)] = [
            (Record(type: "app (0x2)", identifier: "ai.nightr.app"), .menuBarApp),
            (Record(type: "login item (0x4)", identifier: "4.ABCDE12345.ai.nightr.app"), .menuBarApp),
            (Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent"), .loginAgent),
            (Record(type: "agent (0x8)", identifier: "ABCDE12345.ai.nightr.agent"), .loginAgent),
            (Record(type: "legacy daemon (0x10010)", identifier: "16.ABCDE12345.ai.nightr.powerhelper"), .powerHelper)
        ]
        for (record, service) in candidates {
            XCTAssertEqual(try absent(inventory(ownerRecords: [record])), all.subtracting([service]), record.identifier)
        }

        let otherApp = Record(name: "Nightr", type: "app (0x2)", identifier: "2.com.example.ai.nightr.app",
                              url: "file:///Applications/Nightr.app.backup/")
        let otherAgent = Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent.preview",
                                url: "/Library/LaunchAgents/ai.nightr.agent.plist.backup")
        let otherDaemon = Record(type: "daemon (0x10)", identifier: "16.ABCDE12345.ai.nightr.powerhelper.preview",
                                 executable: "/Library/PrivilegedHelperTools/ai.nightr.powerhelper.old",
                                 associated: "[ org.example.ai.nightr.powerhelper, ai.nightr.app.backup ]")
        XCTAssertEqual(try absent(inventory(ownerRecords: [otherApp, otherAgent, otherDaemon])), all)
    }

    func testCanonicalLocalPathsAndBundleRelativeAliasesAreServiceScoped() throws {
        let candidates: [(Record, UninstallServiceKind)] = [
            (Record(type: "app (0x2)", url: "file:///Applications/Nightr.app/"), .menuBarApp),
            (Record(type: "app (0x2)", url: "file://localhost/System/Volumes/Data/Applications/%4Eightr%2Eapp/"), .menuBarApp),
            (Record(type: "app (0x2)", executable: "/applications/Nightr.app/Contents/MacOS/NightrApp"), .menuBarApp),
            (Record(type: "agent (0x8)", url: "file:///Users/example/Library/LaunchAgents/ai.nightr%2Eagent.plist"), .loginAgent),
            (Record(type: "agent (0x8)", url: "./Contents/Library/LaunchAgents/ai.nightr.agent.plist"), .loginAgent),
            (Record(type: "agent (0x8)", executable: "Contents/MacOS/NightrApp"), .loginAgent),
            (Record(type: "daemon (0x10)", url: "file:///Library/LaunchDaemons/ai.nightr.powerhelper.plist"), .powerHelper),
            (Record(type: "daemon (0x10)", url: "Contents/Library/LaunchDaemons/ai.nightr.powerhelper.plist -- file:///"), .powerHelper),
            (Record(type: "daemon (0x10)", executable: "/System/Volumes/Data/Library/PrivilegedHelperTools/ai.nightr.powerhelper"), .powerHelper),
            (Record(type: "daemon (0x10)", executable: "/Contents/MacOS/nightr-powerhelper"), .powerHelper)
        ]
        for (record, service) in candidates {
            XCTAssertEqual(try absent(inventory(ownerRecords: [record])), all.subtracting([service]),
                           "\(record.url), \(record.executable ?? "")")
        }
    }

    func testDisabledAndPendingRecordsWithholdProofAtEveryUID() throws {
        let app = Record(type: "app (0x2)", identifier: "2.ai.nightr.app",
                          disposition: "[disabled, allowed, visible, not notified] (pending authorization) (0x12)")
        let agent = Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent",
                           disposition: "[enabled, disallowed, visible, not notified] (0x1)")
        let helper = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper",
                             disposition: "[disabled, disallowed, visible, notified] (0x18)")
        let base = inventory()
        let pendingApp = try inspect(base + section(502, [app]))
        XCTAssertEqual(pendingApp.absentServices, [.loginAgent, .powerHelper])
        XCTAssertEqual(pendingApp.registeredServices, [.menuBarApp])
        let disallowedAgent = try inspect(base + section(503, [agent]))
        XCTAssertEqual(disallowedAgent.absentServices, [.menuBarApp, .powerHelper])
        XCTAssertEqual(disallowedAgent.registeredServices, [.loginAgent])
        for system in [section(-2, [helper]) + section(0, [Record()]),
                       section(-2, [Record()]) + section(0, [helper])] {
            let pendingHelper = try inspect(system + section(501, [Record()]))
            XCTAssertEqual(pendingHelper.absentServices, [.menuBarApp, .loginAgent])
            XCTAssertEqual(pendingHelper.registeredServices, [.powerHelper])
            XCTAssertTrue(pendingHelper.otherUserServices.isEmpty)
        }
    }

    func testPlainDisabledDirectTombstonesDoNotBlockOwnerOrForeignScopes() throws {
        let tombstones = [
            Record(type: "app (0x2)", identifier: "2.ai.nightr.app", bundle: "ai.nightr.app", disposition: disabled),
            Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent",
                   disposition: "[disabled, disallowed, not notified] (0)"),
            Record(type: "legacy daemon (0x10010)", identifier: "65552.ai.nightr.powerhelper",
                   parent: "2.ai.nightr.app", disposition: disabled)
        ]
        let text = section(-2, tombstones) + section(0, []) + section(501, tombstones) + section(502, tombstones)
        let result = try inspect(text)
        XCTAssertEqual(result.absentServices, all)
        XCTAssertTrue(result.otherUserServices.isEmpty)
        XCTAssertTrue(result.registeredServices.isEmpty)
    }

    func testDisabledAppParentDoesNotMaskEnabledHelper() throws {
        let appIdentity = developmentRequirement("ai.nightr.app")
        let parent = Record(name: "Nightr", type: "app (0x2)", identifier: appIdentity,
                            url: "file:///Applications/Nightr.app/", team: "P9Q8R7S6T5", bundle: "ai.nightr.app",
                            embedded: ["ai.nightr.powerhelper"], disposition: "[disabled, allowed, visible, notified] (10)",
                            flags: nil)
        let helper = Record(type: "daemon (0x10)", identifier: "ai.nightr.powerhelper",
                            url: "Contents/Library/LaunchDaemons/ai.nightr.powerhelper.plist",
                            executable: "Contents/MacOS/nightr-powerhelper", parent: appIdentity,
                            disposition: "[enabled, allowed, visible, notified] (11)", flags: nil)
        var ownerParent = parent
        ownerParent.embedded = []
        let remainingScopes = section(0, []) + section(501, [ownerParent])

        let runningHelper = try inspect(section(-2, [parent, helper]) + remainingScopes)
        XCTAssertEqual(runningHelper.absentServices, [.menuBarApp, .loginAgent])
        XCTAssertEqual(runningHelper.registeredServices, [.powerHelper])
        XCTAssertTrue(runningHelper.otherUserServices.isEmpty)

        var stoppedHelper = helper
        stoppedHelper.disposition = "[disabled, allowed, visible, notified] (10)"
        let stopped = try inspect(section(-2, [parent, stoppedHelper]) + remainingScopes)
        XCTAssertEqual(stopped.absentServices, all)
        XCTAssertTrue(stopped.registeredServices.isEmpty)
        XCTAssertEqual(try absent(section(-2, [stoppedHelper, parent]) + remainingScopes), all)
    }

    func testSystemPendingAppParentRequiresAnIndependentlyIdentifiedHelper() throws {
        let parent = Record(type: "app (0x2)", identifier: "2.ai.nightr.app",
                            url: "/Applications/Nightr.app", team: "ABCDE12345", bundle: "ai.nightr.app",
                            embedded: ["16.ai.nightr.powerhelper"],
                            disposition: "[disabled, allowed, notified] (pending authorization) (0x1a)")
        let helper = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper",
                            url: "Contents/Library/LaunchDaemons/ai.nightr.powerhelper.plist", team: "ABCDE12345",
                            associated: "[ ai.nightr.app ]", parent: "2.ai.nightr.app",
                            disposition: "[enabled, disallowed, not notified] (0x1)")
        // Synthetic mixed inventory: cached Ventura aliases and a newer
        // unrelated role do not change the attribution of either Nightr row.
        let other = Record(type: "system xpcservice (0x4000)",
                           identifier: rootCertificateRequirement("com.example.indexer"),
                           url: "file:///Applications/Example.app/Contents/XPCServices/Indexer.xpc/")
        let owner = section(501, [], migrated: nil, registered: nil)
        for uid in [-2, 0] {
            let otherSystem = section(uid == -2 ? 0 : -2, [], shared: true)
            let observed = try inspect(otherSystem + section(uid, [helper, parent, other]) + owner)
            XCTAssertEqual(observed.absentServices, [.menuBarApp, .loginAgent])
            XCTAssertEqual(observed.registeredServices, [.powerHelper])
            XCTAssertTrue(observed.otherUserServices.isEmpty)
        }

        var unresolvedHelper = helper
        unresolvedHelper.disposition = "[disabled, allowed, notified] (0x2a)"
        let unresolved = try inspect(section(-2, [parent, unresolvedHelper]) + section(0, []) + owner)
        XCTAssertEqual(unresolved.absentServices, [.menuBarApp, .loginAgent])
        XCTAssertTrue(unresolved.registeredServices.isEmpty)

        var wrongParent = helper
        wrongParent.parent = "2.com.example.parent"
        var wrongTeam = helper
        wrongTeam.team = "FGHIJ67890"
        for substitute in [[Record()], [wrongParent], [wrongTeam]] {
            let observed = try inspect(section(-2, [parent] + substitute) + section(0, []) + owner)
            XCTAssertTrue(observed.registeredServices.contains(.menuBarApp))
            XCTAssertFalse(observed.absentServices.contains(.menuBarApp))
        }
        let differentUID = try inspect(section(-2, [parent]) + section(0, [helper]) + owner)
        XCTAssertEqual(differentUID.registeredServices, [.menuBarApp, .powerHelper])

        var flaggedParent = parent
        flaggedParent.disposition = "[disabled, allowed, notified] (pending authorization) (0x3a)"
        let flagged = try inspect(section(-2, [flaggedParent, helper]) + section(0, []) + owner)
        XCTAssertEqual(flagged.registeredServices, [.menuBarApp, .powerHelper])
    }

    func testCompatibleHelperTombstoneResolvesPendingSystemAppAndDeclaration() throws {
        let parent = Record(type: "app (0x2)", identifier: "2.ai.nightr.app", team: "ABCDE12345",
                            embedded: ["16.ai.nightr.powerhelper"],
                            disposition: "[disabled, allowed, notified] (pending authorization) (0x1a)")
        let helper = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper", team: "ABCDE12345",
                            parent: "2.ai.nightr.app", disposition: disabled)
        let owner = section(501, [])
        var withActivity = parent
        withActivity.embedded.append("8192.ai.nightr.app")
        for (uid, app) in [(-2, parent), (0, withActivity)] {
            let otherSystem = section(uid == -2 ? 0 : -2, [])
            for records in [[app, helper], [helper, app]] {
                let observed = try inspect(otherSystem + section(uid, records) + owner)
                XCTAssertEqual(observed.absentServices, all)
                XCTAssertTrue(observed.registeredServices.isEmpty)
                XCTAssertTrue(observed.otherUserServices.isEmpty)
            }
        }

        var wrongParent = helper
        wrongParent.parent = "2.com.example.other"
        var wrongRole = helper
        wrongRole.parent = "4.ai.nightr.app"
        var wrongTeam = helper
        wrongTeam.team = "FGHIJ67890"
        var ambiguous = helper
        ambiguous.identifier = "16.ai.night\u{200E}r.powerhelper"
        for children in [[], [wrongParent], [wrongRole], [wrongTeam], [ambiguous]] {
            let observed = try inspect(section(-2, [parent] + children) + section(0, []) + owner)
            XCTAssertEqual(observed.absentServices, [.loginAgent])
            XCTAssertEqual(observed.registeredServices, [.menuBarApp])
        }
        let differentUID = try inspect(section(-2, [parent]) + section(0, [helper]) + owner)
        XCTAssertEqual(differentUID.absentServices, [.loginAgent])
        XCTAssertEqual(differentUID.registeredServices, [.menuBarApp])

        for disposition in ["[enabled, disallowed, notified] (0x9)",
                            "[disabled, allowed, notified] (pending authorization) (0x1a)"] {
            var live = helper
            live.disposition = disposition
            let observed = try inspect(section(-2, [parent, helper, live]) + section(0, []) + owner)
            XCTAssertEqual(observed.absentServices, [.menuBarApp, .loginAgent])
            XCTAssertEqual(observed.registeredServices, [.powerHelper])
        }
        let unresolved = try inspect(section(-2, [parent, helper, ambiguous]) + section(0, []) + owner)
        XCTAssertEqual(unresolved.absentServices, [.menuBarApp, .loginAgent])
        XCTAssertTrue(unresolved.registeredServices.isEmpty)

        for disposition in ["[enabled, disallowed, notified] (0x9)",
                            "[enabled, disallowed, notified] (pending authorization) (0x19)"] {
            var enabledApp = parent
            enabledApp.disposition = disposition
            let enabled = try inspect(section(-2, [parent, enabledApp, helper]) + section(0, []) + owner)
            XCTAssertEqual(enabled.absentServices, [.loginAgent])
            XCTAssertEqual(enabled.registeredServices, [.menuBarApp])
        }
    }

    func testDirectAndOtherUserPendingLoginRemainRegistered() throws {
        let parent = Record(type: "app (0x2)", identifier: "2.ai.nightr.app",
                            embedded: ["16.ai.nightr.powerhelper"],
                            disposition: "[disabled, allowed, notified] (pending authorization) (0x1a)")
        let helper = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper", parent: "2.ai.nightr.app")
        let system = section(-2, [parent, helper]) + section(0, [])
        let local = try inspect(system + section(501, [parent, helper]))
        XCTAssertEqual(local.registeredServices, [.menuBarApp, .powerHelper])
        XCTAssertEqual(local.absentServices, [.loginAgent])
        XCTAssertTrue(local.otherUserServices.isEmpty)
        let foreign = try inspect(system + section(501, []) + section(502, [parent, helper]))
        XCTAssertEqual(foreign.registeredServices, [.menuBarApp, .powerHelper])
        XCTAssertEqual(foreign.otherUserServices, [.menuBarApp, .powerHelper])

        var enabled = parent
        enabled.disposition = "[enabled, allowed, visible, notified] (0xb)"
        let duplicate = try inspect(section(-2, [parent, enabled, helper]) + section(0, []) + section(501, []))
        XCTAssertEqual(duplicate.registeredServices, [.menuBarApp, .powerHelper])
        XCTAssertEqual(duplicate.absentServices, [.loginAgent])
    }

    func testDisabledDeclarationNeedsSeparateSameScopeTombstone() throws {
        let declaration = Record(team: "ABCDE12345", embedded: ["8.ABCDE12345.ai.nightr.agent"], disposition: disabled)
        let tombstone = Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent", team: "ABCDE12345",
                               parent: "Example Developer", disposition: disabled)
        let unresolved = try inspect(inventory() + section(502, [declaration]) + section(503, [tombstone]))
        XCTAssertEqual(unresolved.absentServices, [.menuBarApp, .powerHelper])
        XCTAssertEqual(unresolved.otherUserServices, [.loginAgent])
        XCTAssertTrue(unresolved.registeredServices.isEmpty)
        let reconciled = try inspect(inventory() + section(502, [declaration, tombstone]))
        XCTAssertEqual(reconciled.absentServices, all)
        XCTAssertTrue(reconciled.otherUserServices.isEmpty)

        var conflictingParent = tombstone
        conflictingParent.parent = "Another Developer"
        var conflictingTeam = tombstone
        conflictingTeam.team = "FGHIJ67890"
        var missingParent = tombstone
        missingParent.parent = nil
        for incompatible in [conflictingParent, conflictingTeam, missingParent] {
            let observed = try inspect(inventory() + section(502, [declaration, incompatible]))
            XCTAssertEqual(observed.absentServices, [.menuBarApp, .powerHelper])
            XCTAssertEqual(observed.otherUserServices, [.loginAgent])
            XCTAssertTrue(observed.registeredServices.isEmpty)
        }

        var pending = declaration
        pending.disposition = "[disabled, allowed, visible, notified] (0x1a)"
        let stillPending = try inspect(inventory() + section(502, [pending, tombstone]))
        XCTAssertEqual(stillPending.otherUserServices, [.loginAgent])
        XCTAssertTrue(stillPending.registeredServices.isEmpty)

        let manualDeclaration = Record(embedded: ["1.ai.nightr.app"], disposition: disabled)
        let appTombstone = Record(type: "app (0x2)", identifier: "2.ai.nightr.app", disposition: disabled)
        XCTAssertEqual(try inspect(inventory() + section(502, [manualDeclaration, appTombstone])).otherUserServices,
                       [.menuBarApp])
    }

    func testDormantDuplicateCannotCancelEnabledOrPendingRegistration() throws {
        let tombstone = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper",
                               disposition: disabled, generation: 99)
        for disposition in [
            "[enabled, allowed, visible, notified] (11)",
            "[enabled, disallowed, visible, notified] (9)",
            "[disabled, allowed, visible, notified] (pending authorization) (0x1a)"
        ] {
            var live = tombstone
            live.disposition = disposition
            live.generation = 1
            for records in [[tombstone, live], [live, tombstone]] {
                let observed = try inspect(inventory(ownerRecords: []) + section(502, records))
                XCTAssertEqual(observed.absentServices, [.menuBarApp, .loginAgent])
                XCTAssertEqual(observed.otherUserServices, [.powerHelper])
                XCTAssertEqual(observed.registeredServices, [.powerHelper])
            }
        }
        let conflicting = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper",
                                 associated: "[ ai.nightr.agent ]")
        let observed = try inspect(inventory(ownerRecords: [tombstone, conflicting]))
        XCTAssertEqual(observed.registeredServices, [.powerHelper])
        XCTAssertEqual(observed.absentServices, [.menuBarApp])
    }

    func testUncertainDispositionsKeepForeignConflicts() throws {
        for disposition in [
            "[disabled, allowed, visible, notified] (0x2a)",
            "[disabled, allowed, visible, notified] (0xb)",
            "[enabled, allowed, visible, notified] (0xa)",
            "[disabled, disallowed, visible, notified] (0xa)",
            "[disabled, allowed, visible, not notified] (0xa)",
            "[disabled, enabled, allowed, visible, notified] (0xa)",
            "[disabled, disabled, allowed, visible, notified] (0xa)",
            "[disabled, allowed, visible, notified, stale] (0xa)",
            "[allowed, visible, notified] (0xa)"
        ] {
            let record = Record(type: "app (0x2)", identifier: "2.ai.nightr.app", disposition: disposition)
            let observed = try inspect(inventory() + section(502, [record]))
            XCTAssertEqual(observed.absentServices, [.loginAgent, .powerHelper], disposition)
            XCTAssertEqual(observed.otherUserServices, [.menuBarApp], disposition)
            XCTAssertTrue(observed.registeredServices.isEmpty, disposition)
        }
        for pending in ["[disabled, allowed, visible, notified] (pending authorization) (0xa)",
                        "[disabled, allowed, visible, notified] (0x1a)"] {
            let app = Record(type: "app (0x2)", identifier: "2.ai.nightr.app", disposition: pending)
            let observed = try inspect(inventory() + section(502, [app]))
            XCTAssertEqual(observed.absentServices, [.loginAgent, .powerHelper], pending)
            XCTAssertEqual(observed.otherUserServices, [.menuBarApp], pending)
            XCTAssertEqual(observed.registeredServices, [.menuBarApp], pending)
        }
    }

    func testDirectRegistrationSurvivesAncillaryDispositionBits() throws {
        for disposition in [
            "[enabled, allowed, visible, notified] (0x2b)",
            "[enabled, disallowed, visible, notified] (0x29)",
            "[disabled, allowed, notified] (pending authorization) (0x2a)",
            "[disabled, allowed, notified] (0x3a)"
        ] {
            let agent = Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent", disposition: disposition)
            let observed = try inspect(inventory() + section(502, [agent]))
            XCTAssertEqual(observed.registeredServices, [.loginAgent], disposition)
            XCTAssertEqual(observed.otherUserServices, [.loginAgent], disposition)
            XCTAssertEqual(observed.absentServices, [.menuBarApp, .powerHelper], disposition)
        }
        let contradictory = Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent",
                                   disposition: "[enabled, disabled, allowed, notified] (0x2b)")
        let observed = try inspect(inventory() + section(502, [contradictory]))
        XCTAssertTrue(observed.registeredServices.isEmpty)
        XCTAssertEqual(observed.otherUserServices, [.loginAgent])
        XCTAssertEqual(observed.absentServices, [.menuBarApp, .powerHelper])
    }

    func testDisabledAttributionAndAmbiguousIdentitiesAreNotTombstones() throws {
        let cases: [(Record, Set<UninstallServiceKind>)] = [
            (Record(type: "agent (0x8)", identifier: "8.ai.nightr.app", disposition: disabled), [.loginAgent]),
            (Record(type: "app (0x2)", url: "/Applications/Nightr.app/", disposition: disabled), [.menuBarApp]),
            (Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper",
                    associated: "[ ai.nightr.agent ]", disposition: disabled), [.loginAgent, .powerHelper]),
            (Record(type: "daemon (0x10)", identifier: "2.ai.nightr.app", disposition: disabled), [.menuBarApp, .powerHelper]),
            (Record(type: "login item (0x4)", identifier: "4.ai.nightr.app", disposition: disabled), [.menuBarApp]),
            (Record(type: "agent (0x8)", identifier: "123.ai.nightr.agent", disposition: disabled), all)
        ]
        for (record, services) in cases {
            let result = try inspect(inventory() + section(502, [record]))
            XCTAssertEqual(result.absentServices, all.subtracting(services))
            XCTAssertEqual(result.otherUserServices, services)
            XCTAssertTrue(result.registeredServices.isEmpty)
        }
    }

    func testAcceptsVersionedHomebrewLabelsAndUnicodeDisplayMetadata() throws {
        let developer = Record(name: "WhatsApp\u{200E}", identifier: "Example équipe",
                               embedded: ["homebrew.mxcl.postgresql@16", "8.sh.brew.postgresql@16", "Index équipe (auxiliary)"])
        let agent = Record(name: "PostgreSQL 16", type: "legacy agent (0x10008)", identifier: "8.homebrew.mxcl.postgresql@16",
                           url: "file:///Users/example/Library/LaunchAgents/homebrew.mxcl.postgresql@16.plist",
                           associated: "[ sh.brew.postgresql@16, ai.nightr.agent@16 ]")
        let result = try inspect(inventory(ownerRecords: [developer]) + section(502, [agent]))
        XCTAssertEqual(result.absentServices, all)
        XCTAssertTrue(result.otherUserServices.isEmpty)
        let related = Record(embedded: ["file:///Applications/Nightr.app/", " 16.ai.nightr.powerhelper "])
        XCTAssertEqual(try absent(inventory(ownerRecords: [related])), [.loginAgent])
    }

    func testInvisibleFormattingCannotHideServiceOrChangeStructure() throws {
        let formattedAgent = Record(type: "agent (0x8)", identifier: "8.ai.night\u{200E}r.agent", disposition: disabled)
        let formattedChild = Record(embedded: ["16.ai.nightr.\u{034F}powerhelper"], disposition: disabled)
        let tombstone = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper", disposition: disabled)
        let formattedPath = Record(type: "app (0x2)", url: "file:///Applications/Night%E2%80%8Er.app/")
        let observed = try inspect(inventory() + section(502, [formattedAgent, formattedChild, tombstone, formattedPath]))
        XCTAssertTrue(observed.absentServices.isEmpty)
        XCTAssertEqual(observed.otherUserServices, all)

        let base = inventory(ownerRecords: [formattedChild])
        XCTAssertThrowsError(try inspect(base.replacingOccurrences(of: "Records for UID", with: "Records f\u{200E}or UID")))
        XCTAssertThrowsError(try inspect(base.replacingOccurrences(of: "    #1:", with: "    #\u{200E}1:")))
        for character in ["\u{001B}", "\r", "\u{2028}", "\u{2029}"] {
            XCTAssertThrowsError(try inspect(inventory(ownerRecords: [Record(name: "Metadata\(character)continued")])))
        }
    }

    func testRecognizesAppleDevelopmentRequirementsWithoutEvaluatingAlternatives() throws {
        let identity = developmentRequirement("ai.nightr.powerhelper")
        let helper = Record(type: "daemon (0x10)", identifier: identity)
        let registered = try inspect(inventory(ownerRecords: [helper]))
        XCTAssertEqual(registered.absentServices, [.menuBarApp, .loginAgent])
        XCTAssertEqual(registered.registeredServices, [.powerHelper])
        let other = Record(type: "daemon (0x10)", identifier: developmentRequirement("ai.nightr.powerhelper@16"))
        XCTAssertEqual(try absent(inventory(ownerRecords: [other])), all)
        let parent = Record(type: "daemon (0x10)", parent: developmentRequirement("ai.nightr.app"))
        let association = try inspect(inventory(ownerRecords: [parent]))
        XCTAssertEqual(association.absentServices, [.menuBarApp, .loginAgent])
        XCTAssertTrue(association.registeredServices.isEmpty)

        let bare = Record(type: "app (0x2)", identifier: "identifier \"ai.nightr.app\"")
        XCTAssertEqual(try inspect(inventory(ownerRecords: [bare])).registeredServices, [.menuBarApp])
        let display = Record(name: "Identifier Tools", identifier: "Identifier Studio", parent: "Identifier Collective")
        XCTAssertEqual(try absent(inventory(ownerRecords: [display])), all)

        for alternative in [" or identifier \"com.example.other\"", " and identifier \"com.example.other\""] {
            XCTAssertThrowsError(try absent(inventory(ownerRecords: [Record(type: "daemon (0x10)",
                                                                           identifier: identity + alternative)])))
        }
        let anchorFirst = Record(type: "daemon (0x10)",
                                 identifier: "anchor apple generic and identifier \"ai.nightr.powerhelper\"")
        XCTAssertEqual(try inspect(inventory(ownerRecords: [anchorFirst])).registeredServices, [.powerHelper])
        XCTAssertThrowsError(try absent(inventory(ownerRecords: [
            Record(type: "daemon (0x10)", identifier: "anchor apple generic or identifier \"ai.nightr.powerhelper\"")
        ])))
    }

    func testDeclarationsAndAssociationsWithoutAStandaloneServiceRecordCount() throws {
        let bundle = Record(type: "app (0x2)", bundle: "ai.nightr.app")
        let associated = Record(type: "agent (0x8)", associated: "[ com.example.app, ai.nightr.app ]")
        let parent = Record(type: "daemon (0x10)", parent: "16.ABCDE12345.ai.nightr.powerhelper")
        let embedded = Record(embedded: ["8.ABCDE12345.ai.nightr.agent", "2.ai.nightr.app", "16.ai.nightr.powerhelper"])

        XCTAssertEqual(try absent(inventory(ownerRecords: [bundle])), [.loginAgent, .powerHelper])
        XCTAssertEqual(try absent(inventory(ownerRecords: [associated])), [.menuBarApp, .powerHelper])
        XCTAssertEqual(try absent(inventory(ownerRecords: [parent])), [.menuBarApp, .loginAgent])
        XCTAssertEqual(try absent(inventory(ownerRecords: [embedded])), [])
    }

    func testCLIOnlyHelperAttributionDoesNotDeclareMenuBarOrAgentRegistration() throws {
        let developer = Record(embedded: ["16.ABCDE12345.ai.nightr.powerhelper"])
        let helper = Record(type: "daemon (0x10)", identifier: "16.ABCDE12345.ai.nightr.powerhelper",
                            url: "Contents/Library/LaunchDaemons/ai.nightr.powerhelper.plist", team: "ABCDE12345",
                            executable: "Contents/MacOS/nightr-powerhelper",
                            bundle: "ai.nightr.app", associated: "[ ai.nightr.app ]", parent: "2.ai.nightr.app")
        let rootInventory = section(-2, [developer, helper]) + section(0, [Record()])
        XCTAssertEqual(try absent(rootInventory + section(501, [Record()])), [.menuBarApp, .loginAgent])
        XCTAssertEqual(try absent(rootInventory + section(501, [
            Record(type: "app (0x2)", identifier: "2.ai.nightr.app", url: "file:///Applications/Nightr.app/")
        ])), [.loginAgent])
    }

    func testAmbiguousRelatedRecordsCannotEstablishAbsence() throws {
        let unknownRole = Record(embedded: ["999.ai.nightr.app"])
        let conflictedRoles = Record(type: "daemon (0x10)", identifier: "2.ai.nightr.app")
        let unscopedAssociation = Record(associated: "[ ai.nightr.app ]")
        XCTAssertEqual(try absent(inventory(ownerRecords: [unknownRole])), [])
        XCTAssertEqual(try absent(inventory(ownerRecords: [conflictedRoles])), [.loginAgent])
        XCTAssertEqual(try absent(inventory(ownerRecords: [unscopedAssociation])), [])
    }

    func testAcceptsVenturaRequirementAliasesOptionalScopeFlagsAndDecimalDispositions() throws {
        let editor = Record(type: "app (0x2)", identifier: requirement("com.example.editor"),
                            url: "file:///Applications/Example%20Editor.app/", team: "P9Q8R7S6T5",
                            disposition: "[disabled, allowed, visible, not notified] (2)", flags: nil)
        let background = Record(type: "agent (0x8)", identifier: "com.example.indexer",
                                 parent: requirement("P9Q8R7S6T5.ai.nightr.app"),
                                 disposition: "[enabled, disallowed, visible, notified] (9)", flags: nil)
        let app = Record(type: "app (0x2)", identifier: requirement("ai.nightr.app"),
                         disposition: "[disabled, allowed, notified] (10)", flags: nil)
        let declarer = Record(type: "app (0x2)", identifier: requirement("P9Q8R7S6T5.com.example.suite"),
                              embedded: ["ai.nightr.powerhelper"],
                              disposition: "[enabled, allowed, notified] (11)", flags: nil)
        let system = section(-2, [editor], registered: nil) + section(0, [], migrated: false, registered: nil)

        XCTAssertEqual(try absent(system + section(501, [], migrated: nil, registered: nil)), all)
        XCTAssertEqual(try absent(system + section(501, [background], registered: nil)), [.menuBarApp, .powerHelper])
        XCTAssertEqual(try absent(system + section(501, [app], registered: nil)), all)
        XCTAssertEqual(try absent(system + section(501, [declarer], registered: nil)), [.menuBarApp, .loginAgent])
    }

    func testVenturaSharedFileListAndRootCertificateRequirements() throws {
        // Format-based Ventura fixture with synthetic records, complete
        // numbering, and both required system sections.
        let suite = rootCertificateRequirement("com.example.Editor.Menu")
        let app = Record(name: "Editor Menu", type: "app (0x2)", identifier: suite,
                         url: "file:///Applications/Example%20Editor.app/Contents/Library/LoginItems/Editor%20Menu.app/",
                         bundle: "com.example.Editor.Menu", disposition: "[disabled, allowed, visible, not notified] (2)",
                         flags: nil)
        let child = Record(name: "Editor Monitor", type: "login item (0x4)",
                           identifier: rootCertificateRequirement("com.example.Editor.Monitor"),
                           url: "Contents/Library/LoginItems/Editor%20Monitor.app", bundle: "com.example.Editor.Monitor",
                           parent: suite, disposition: "[enabled, disallowed, visible, notified] (9)", flags: nil)
        let agent = Record(type: "curated legacy agent (0x90008)", identifier: rootCertificateRequirement("ai.nightr.agent"),
                           url: "file:///Library/LaunchAgents/ai.nightr.agent.plist",
                           disposition: "[enabled, allowed, visible, notified] (11)", flags: nil)
        let helper = Record(type: "daemon (0x10)",
                            identifier: "anchor apple generic and identifier \"16.ABCDE12345.ai.nightr.powerhelper\""
                                + " and certificate leaf[subject.OU] = ABCDE12345",
                            team: "ABCDE12345", parent: rootCertificateRequirement("ai.nightr.app"),
                            disposition: "[enabled, allowed, visible, notified] (11)", flags: nil)
        let data = section(-2, [helper], shared: true, registered: false)
            + section(0, [], migrated: false, shared: false, registered: nil)
            + section(501, [app, child, agent], shared: true, registered: nil)
        let observed = try inspect(data)
        XCTAssertEqual(observed.absentServices, [.menuBarApp])
        XCTAssertEqual(observed.registeredServices, [.loginAgent, .powerHelper])
        XCTAssertTrue(observed.otherUserServices.isEmpty)
    }

    func testOpaqueRequirementsAreAcceptedOnlyWithoutNightrEvidence() throws {
        let other = "identifier \"com.example.ai.nightr.app\" and certificate leaf = H\"ABCDEF\""
        let near = "anchor apple generic and identifier \"ai.nightr.app.preview\" and entitlement[\"com.example.sync\"] exists"
        let thirdParty = Record(type: "app (0x2)", identifier: other, url: "file:///Applications/Example.app/",
                                bundle: "com.example.ai.nightr.app", parent: near)
        XCTAssertEqual(try absent(inventory(ownerRecords: [thirdParty])), all)

        for related in [
            "identifier \"16.ABCDE12345.ai.nightr.powerhelper\" and certificate leaf = H\"ABCDEF\"",
            "identifier \"com.example.other\" or identifier \"ai.night\u{200E}r.app\"",
            "anchor apple generic and entitlement[\"ai.nightr.agent\"] exists",
            "identifier \"com.example.other\" and entitlement[\"path\"] = \"file://localhost/System/Volumes/Data/Applications/%4Eightr.app/\"",
            "identifier \"com.example.other\" and entitlement[\"path\"] = \"file:///Applications/Nightr.app#item\"",
            "identifier \"com.example.other\" and entitlement[\"body\"] = \"look at /Applications/Nightr.app/Contents/MacOS/NightrApp\""
        ] {
            XCTAssertThrowsError(try inspect(inventory(ownerRecords: [Record(type: "app (0x2)", identifier: related)])),
                                 related)
        }
        XCTAssertThrowsError(try inspect(inventory(ownerRecords: [
            Record(type: "app (0x2)", identifier: other, url: "file:///Applications/Nightr.app/")
        ])))
    }

    func testRejectsUnsupportedRequirementAliasesAndMalformedDecimalDispositions() {
        for alias in [
            "identifier \"ai.nightr.app and anchor apple generic",
            "identifier \"ai.nightr.app\" and anchor apple",
            "identifier \"com.example.app\" and anchor apple generic or identifier \"ai.nightr.app\"",
            "identifier \"com.example.app\" and anchor apple generic and certificate leaf[subject.CN] =",
            "identifier \"com.example.app\" and certificate root = H\"unterminated"
        ] {
            XCTAssertThrowsError(try absent(inventory(ownerRecords: [Record(type: "app (0x2)", identifier: alias)])), alias)
            XCTAssertThrowsError(try absent(inventory(ownerRecords: [Record(parent: alias)])), alias)
        }
        for suffix in ["+11", "011", "-1", "11 extra", "0x", "18446744073709551616"] {
            let record = Record(disposition: "[enabled, allowed, notified] (\(suffix))", flags: nil)
            XCTAssertThrowsError(try absent(inventory(ownerRecords: [record])), suffix)
        }
    }

    func testUserItemIdentifiersRecognizeCanonicalAndBundleRelativeLocations() throws {
        let type = "user item (0x1)"
        let other = Record(type: type, identifier: "file:///Users/example/bin/refresh-index",
                           url: "file:///Users/example/bin/refresh-index")
        let system = section(-2, [Record()], migrated: nil, registered: nil) + section(0, [])
        XCTAssertEqual(try absent(system + section(501, [other])), all)
        for identifier in [
            "file://localhost/System/Volumes/Data/Applications/%4Eightr.app/",
            "/Applications/Nightr.app/Contents/MacOS/NightrApp",
            "1.Contents/MacOS/NightrApp",
            "file:Contents/MacOS/%4EightrApp",
            "./Contents/MacOS/NightrApp -- file:///Applications/Nightr.app/"
        ] {
            let item = Record(type: type, identifier: identifier,
                              disposition: "[disabled, allowed, notified] (0xa)")
            XCTAssertEqual(try absent(system + section(501, [item])), [.loginAgent, .powerHelper], identifier)
        }
        let malformed = Record(type: type, identifier: "file:///Applications/%ZZightr.app/")
        XCTAssertThrowsError(try absent(system + section(501, [malformed])))
    }

    func testMacOS27MetadataAndUnrelatedBackgroundRolesAreAccepted() throws {
        let daemon = Record(type: "legacy daemon (0x10010)", identifier: "16.com.example.sync",
                            url: "/Library/LaunchDaemons/com.example.sync.plist",
                            disposition: "[disabled, allowed, notified] (pending authorization) (0x1a)",
                            flags: "[ legacy, managed ] (0x9)", lastUse: "2028-02-29 13:06:27+05:45")
        let task = Record(type: "background tasks (0x2000)", identifier: "8192.com.example.notes",
                           parent: "2.com.example.notes", flags: "[  ] (0x1000000000000000)", lastUse: "(null)")
        let tile = Record(type: "dock tile (0x80)", identifier: "128.com.example.notes.dock-tile",
                           url: "Contents/PlugIns/Notes.docktileplugin", parent: "2.com.example.notes",
                           lastUse: "2028-03-01 08:07:06Z")
        let root = section(-2, [daemon]) + section(0, [Record()], migrated: nil, registered: nil)
        let owner = section(501, [task, tile], migrated: nil, registered: nil)

        XCTAssertEqual(try absent(root + owner + payloadTrailer), all)
    }

    func testMacOSActivityRowDoesNotWithholdOwnerOrForeignRemovalProofs() throws {
        // Public macOS 27 inventories show separate login and activity rows,
        // with allowed, disallowed and alerted activity and optional Last Use.
        let app = Record(name: "Nightr", type: "app (0x2)", identifier: "2.ai.nightr.app",
                         url: "/Applications/Nightr.app", disposition: "[disabled, disallowed, notified] (0x8)",
                         flags: nil, lastUse: "2028-03-01 13:05:27+01:00")
        var allowed = backgroundActivity
        allowed.disposition = "[enabled, allowed, notified] (0xb)"
        allowed.lastUse = nil
        allowed.flags = "[  ] (0x1000000000000000)"
        var alerted = backgroundActivity
        alerted.disposition = "[enabled, disallowed, notified, alerted] (0x29)"
        var allowedAlerted = allowed
        allowedAlerted.disposition = "[enabled, allowed, notified, alerted] (0x2b)"
        var notNotified = allowed
        notNotified.disposition = "[enabled, allowed, not notified] (0x3)"
        for uid in [501, 502] {
            let system = section(-2, []) + section(0, [])
            let otherOwner = uid == 501 ? "" : section(501, [])
            for activity in [backgroundActivity, allowed, alerted, allowedAlerted, notNotified] {
                let observed = try inspect(system + otherOwner + section(uid, [app, activity]))
                XCTAssertEqual(observed.absentServices, all, "UID \(uid): \(activity.disposition)")
                XCTAssertTrue(observed.registeredServices.isEmpty, "UID \(uid)")
                XCTAssertTrue(observed.otherUserServices.isEmpty, "UID \(uid)")
            }
        }
    }

    func testExactEmbeddedActivityDoesNotWithholdAppRemovalProofs() throws {
        let container = Record(type: "app (0x2)", identifier: "2.ai.nightr.app", url: "/Applications/Nightr.app",
                               bundle: "ai.nightr.app", embedded: ["8192.ai.nightr.app"], disposition: disabled)
        let owner = try inspect(inventory(ownerRecords: [container]))
        let foreign = try inspect(inventory() + section(502, [container]))
        for observed in [owner, foreign] {
            XCTAssertEqual(observed.absentServices, all)
            XCTAssertTrue(observed.registeredServices.isEmpty)
            XCTAssertTrue(observed.otherUserServices.isEmpty)
        }
        let otherContainer = Record(type: "app (0x2)", identifier: "2.com.example.other",
                                    embedded: ["8192.ai.nightr.app"], disposition: disabled)
        var contradictory = container
        contradictory.executable = "/Library/PrivilegedHelperTools/ai.nightr.powerhelper"
        for record in [otherContainer, contradictory] {
            XCTAssertEqual(try inspect(inventory() + section(502, [record])).otherUserServices, all)
        }
        for alias in ["8192.ai.nightr.ap\u{200B}p", "8192.ai.nightr.app ", requirement("8192.ai.nightr.app")] {
            var disguised = container
            disguised.embedded = [alias]
            XCTAssertEqual(try inspect(inventory() + section(502, [disguised])).otherUserServices, all, alias)
        }
        var pending = container
        pending.disposition = "[disabled, disallowed, notified] (pending authorization) (0x18)"
        let pendingLogin = try inspect(inventory() + section(502, [pending]))
        XCTAssertEqual(pendingLogin.absentServices, [.loginAgent, .powerHelper])
        XCTAssertEqual(pendingLogin.registeredServices, [.menuBarApp])
        XCTAssertEqual(pendingLogin.otherUserServices, [.menuBarApp])
    }

    func testActivityDoesNotHideActiveServicesOrAmbiguousRecords() throws {
        let app = Record(type: "app (0x2)", identifier: "2.ai.nightr.app", disposition: "[enabled, disallowed, notified] (0x9)")
        let helper = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper")
        let agent = Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent",
                           disposition: "[disabled, allowed, notified] (pending authorization) (0x1a)")
        let observed = try inspect(section(-2, [helper]) + section(0, []) + section(501, [backgroundActivity, app])
                                   + section(502, [backgroundActivity, agent]))
        XCTAssertEqual(observed.registeredServices, all)
        XCTAssertTrue(observed.absentServices.isEmpty)
        XCTAssertEqual(observed.otherUserServices, [.loginAgent])

        var alias = backgroundActivity
        alias.identifier = "8192.ABCDE12345.ai.nightr.app"
        var padded = backgroundActivity
        padded.identifier += " "
        var executable = backgroundActivity
        executable.executable = "Contents/MacOS/nightr-powerhelper"
        var path = backgroundActivity
        path.url = "/Applications/Nightr.app"
        var association = backgroundActivity
        association.associated = "[ ai.nightr.agent ]"
        var declaration = backgroundActivity
        declaration.embedded = ["16.ai.nightr.powerhelper"]
        var wrongParent = backgroundActivity
        wrongParent.parent = "2.com.example.other"
        for record in [alias, padded, executable, path, association, declaration, wrongParent] {
            let ambiguous = try inspect(inventory() + section(502, [record]))
            XCTAssertTrue(ambiguous.absentServices.isEmpty, record.identifier)
            XCTAssertEqual(ambiguous.otherUserServices, all, record.identifier)
        }
        for disposition in [
            "[enabled, allowed, notified] (0x9)",
            "[enabled, disallowed, notified, alerted] (0x9)",
            "[enabled, disallowed, notified] (0x29)",
            "[enabled, disallowed, alerted] (0x29)",
            "[enabled, disallowed, notified, alerted, alerted] (0x29)",
            "[enabled, disallowed, notified, alerted] (0x69)",
            "[enabled, disallowed, notified, alerted] (pending authorization) (0x39)"
        ] {
            var conflicting = backgroundActivity
            conflicting.disposition = disposition
            let ambiguous = try inspect(inventory() + section(502, [conflicting]))
            XCTAssertTrue(ambiguous.absentServices.isEmpty, disposition)
            XCTAssertEqual(ambiguous.otherUserServices, all, disposition)
        }
        var unfamiliar = backgroundActivity
        unfamiliar.type = "user xpcservice (0x2000)"
        XCTAssertThrowsError(try inspect(inventory(ownerRecords: [unfamiliar])))
        let malformed = section(502, [backgroundActivity]).replacingOccurrences(of: "           Generation: 0\n", with: "")
        XCTAssertThrowsError(try inspect(inventory() + malformed))
    }

    func testAmbiguousBackgroundTasksAndRelatedDockTilesWithholdAllProofs() throws {
        let task = Record(type: "background tasks (0x2000)", identifier: "8192.ai.nightr.app")
        let tile = Record(type: "dock tile (0x80)", identifier: "128.ai.nightr.app.dock-tile",
                           url: "Contents/PlugIns/Example.docktileplugin")
        let associatedTile = Record(type: "dock tile (0x80)", identifier: "128.com.example.dock-tile",
                                     associated: "[ ai.nightr.agent ]")
        for record in [task, tile, associatedTile] {
            let observed = try inspect(inventory() + section(502, [record], migrated: nil, registered: nil))
            XCTAssertEqual(observed.absentServices, [])
            XCTAssertEqual(observed.otherUserServices, all)
        }
    }

    func testMalformedTypeDescriptionsRefuseEvenWhenUnrelated() {
        for type in ["future task 0x4000", "future task (0xBADHEX)", "legacy agent (0x10010)", "daemon (0x10010)"] {
            let unknown = Record(type: type, identifier: "com.example.scheduler",
                                 url: "file:///Applications/Example%20Scheduler.app/")
            XCTAssertThrowsError(try inspect(inventory() + section(502, [unknown])), type)
        }
    }

    func testUnfamiliarTaggedRolesAreIgnoredOnlyWhenUnrelated() throws {
        // The tag numbers are synthetic; no XPC role semantics are assumed.
        let type = "user xpcservice (0x8000)"
        let other = Record(type: type, identifier: "32768.com.example.Agent",
                           url: "file:///Applications/Example.app/Contents/XPCServices/Agent.xpc/")
        let near = Record(type: "system xpcservice (0x4000)", identifier: "ai.nightr.agent-preview",
                          url: "file:///Applications/Nightr.app.backup/")
        let reusedNumber = Record(type: "system xpcservice (0x10)", identifier: "com.example.worker")
        let unrelated = try inspect(inventory(ownerRecords: [other, near, reusedNumber]))
        XCTAssertEqual(unrelated.absentServices, all)
        XCTAssertTrue(unrelated.registeredServices.isEmpty)
        for record in [
            Record(name: "ai.nightr.agent", type: type),
            Record(type: type, identifier: "32768.ABCDE12345.ai.nightr.agent"),
            Record(type: type, identifier: "32768.ai.nightr.app.worker"),
            Record(type: type, url: "file:///System/Volumes/Data/Applications/%4Eightr.app/Contents/XPCServices/Agent.xpc/"),
            Record(type: type, executable: "/Library/PrivilegedHelperTools/ai.nightr.powerhelper"),
            Record(type: type, bundle: "ai.nightr.app"),
            Record(type: type, associated: "[ ai.nightr.agent ]"),
            Record(type: type, parent: requirement("ai.nightr.app")),
            Record(type: type, embedded: ["16.ai.nightr.powerhelper"])
        ] {
            XCTAssertThrowsError(try inspect(inventory() + section(502, [record])))
        }
        let malformed = section(502, [other]).replacingOccurrences(of: "           Generation: 0\n", with: "")
        XCTAssertThrowsError(try inspect(inventory() + malformed))
    }

    func testLastUseValidatesWholeDatesAndTimeZones() throws {
        let timestamp = "2028-02-29 05:17:03-03:30"
        let record = Record(embedded: ["ai.nightr.agent"],
                            disposition: "[disabled, allowed, notified] (pending authorization) (0x1a)",
                            lastUse: timestamp)
        let text = inventory(ownerRecords: [record])
        XCTAssertEqual(try absent(text), [.menuBarApp, .powerHelper])
        for value in [
            "", " 2028-02-29 05:17:03Z", "2028-02-29 05:17:03Z ", "null",
            "2027-02-29 05:17:03Z", "2028-02-30 05:17:03Z", "0000-01-01 05:17:03Z",
            "2028-02-29 24:00:00Z", "2028-02-29 05:17:60Z", "2028-02-29T05:17:03Z",
            "2028-02-29 05:17:03", "2028-02-29 05:17:03.1Z", "2028-02-29 05:17:03-0330",
            "2028-02-29 05:17:03+15:00", "2028-02-29 05:17:03-14:01", "2028-02-29 05:17:03+03:60"
        ] {
            XCTAssertThrowsError(try absent(text.replacingOccurrences(of: timestamp, with: value)), value)
        }
        XCTAssertThrowsError(try absent(text + "             Last Use: (null)\n"))
        for annotation in ["(pending)", "(pending authorization) (pending authorization)", "(authorization pending)"] {
            XCTAssertThrowsError(try absent(text.replacingOccurrences(of: "(pending authorization)", with: annotation)),
                                 annotation)
        }
    }

    func testMDMPayloadTrailerRequiresCompleteNumberedUUIDRows() throws {
        let base = inventory()
        XCTAssertEqual(try absent(base + payloadTrailer), all)
        for tail in [
            "========================\n\n MDM Payload UUIDs:\n\n",
            payloadTrailer.replacingOccurrences(of: "   1:", with: "   #1:"),
            payloadTrailer.replacingOccurrences(of: "   2:", with: "   3:"),
            payloadTrailer.replacingOccurrences(of: "   2:", with: "   1:"),
            payloadTrailer.replacingOccurrences(of: "A67DB6D6-9EB2-4DDC-A7D2-EBE8CFD136DB", with: "A67DB6D6-9EB2"),
            payloadTrailer.replacingOccurrences(of: "A67DB6D6-9EB2-4DDC-A7D2-EBE8CFD136DB", with: "ai.nightr.app"),
            payloadTrailer.replacingOccurrences(of: "A67DB6D6-9EB2-4DDC-A7D2-EBE8CFD136DB", with: "1cd802d2-ebc8-416c-8d85-79f125671113"),
            payloadTrailer.trimmingCharacters(in: .newlines),
            payloadTrailer + section(502, [Record()]),
            payloadTrailer + payloadTrailer
        ] {
            XCTAssertThrowsError(try absent(base + tail))
        }
    }

    func testAttributionPreservesServicePrefixConflictsWithoutTreatingAppOwnershipAsLogin() throws {
        let parent = Record(type: "daemon (0x10)", parent: requirement("8.P9Q8R7S6T5.ai.nightr.powerhelper"))
        let bundle = Record(bundle: "16.ai.nightr.agent")
        let associated = Record(associated: "[ 2.ai.nightr.powerhelper ]")
        let unknown = Record(associated: "[ 123.ai.nightr.agent ]")
        let unknownModifier = Record(associated: "[ 131080.ai.nightr.agent ]")
        let helper = Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper",
                            parent: requirement("2.P9Q8R7S6T5.ai.nightr.app"))
        XCTAssertEqual(try absent(inventory(ownerRecords: [parent])), [.menuBarApp])
        XCTAssertEqual(try absent(inventory(ownerRecords: [bundle])), [.menuBarApp])
        XCTAssertEqual(try absent(inventory(ownerRecords: [associated])), [.loginAgent])
        XCTAssertEqual(try absent(inventory(ownerRecords: [unknown])), [])
        XCTAssertEqual(try absent(inventory(ownerRecords: [unknownModifier])), [])
        XCTAssertEqual(try absent(inventory(ownerRecords: [helper])), [.menuBarApp, .loginAgent])
    }

    func testInspectionReportsForeignServicesIndependentlyOfOwnerOrSystemRecords() throws {
        let system = section(-2, [Record(embedded: ["ai.nightr.powerhelper"])]) +
            section(0, [Record(type: "daemon (0x10)", identifier: "16.ai.nightr.powerhelper")])
        let agent = Record(type: "agent (0x8)", identifier: "8.ai.nightr.agent",
                           disposition: "[disabled, allowed, notified] (pending authorization) (0x1a)")
        let otherUsers = section(502, [agent]) + section(503, [Record(embedded: ["ai.nightr.app"])])
        for ownerRecords in [[Record()], []] {
            let base = system + section(501, ownerRecords)
            let systemOnly = try inspect(base)
            XCTAssertEqual(systemOnly.absentServices, [.menuBarApp, .loginAgent])
            XCTAssertEqual(systemOnly.otherUserServices, [])
            XCTAssertEqual(systemOnly.registeredServices, [.powerHelper])
            let foreign = try inspect(base + otherUsers)
            XCTAssertEqual(foreign.absentServices, [])
            XCTAssertEqual(foreign.otherUserServices, [.menuBarApp, .loginAgent])
            XCTAssertEqual(foreign.registeredServices, [.loginAgent, .powerHelper])
        }
        let ownerAndSystem = try inspect(system + section(501, [agent]))
        XCTAssertEqual(ownerAndSystem.absentServices, [.menuBarApp])
        XCTAssertEqual(ownerAndSystem.otherUserServices, [])
    }

    func testMissingInvalidAndDuplicateScopesWithholdAllProofs() {
        let base = inventory()
        let composite = section(-2, [Record()])
        let root = section(0, [Record()])
        let owner = section(501, [Record()])
        let foreign = section(502, [Record()])
        let emptyForeign = section(502, [])
        let sharedFileList = section(502, [], shared: true)
        let cases: [(String, String)] = [
            ("missing composite", root + owner),
            ("missing root", composite + owner),
            ("missing owner", composite + root + foreign),
            ("duplicate UID", base + owner),
            ("duplicate owner UUID", base + section(502, [Record()], uuid: scopeUUID(501).lowercased())),
            ("invalid UUID", base + section(502, [Record()], uuid: "not-a-uuid")),
            ("empty UID", base.replacingOccurrences(of: "UID 501 : ", with: "UID : ")),
            ("noncanonical UID", base.replacingOccurrences(of: "UID 501 : ", with: "UID 0501 : ")),
            ("unsupported UID", base.replacingOccurrences(of: "UID 501 : ", with: "UID -1 : ")),
            ("out-of-range UID", base.replacingOccurrences(of: "UID 501 : ", with: "UID 4294967296 : ")),
            ("unrecognized metadata", base.replacingOccurrences(of: " LaunchServices registered: false", with: " LaunchServices registered: unavailable")),
            ("duplicate metadata", base.replacingOccurrences(of: " ServiceManagement migrated: true",
                                                              with: " ServiceManagement migrated: true\n ServiceManagement migrated: false")),
            ("incomplete metadata", base + section(502, [], migrated: nil, registered: false)),
            ("incomplete shared file list metadata", base + section(502, [], migrated: nil, shared: true, registered: nil)),
            ("malformed shared file list metadata", base + sharedFileList
                .replacingOccurrences(of: "SharedFileList migrated: true", with: "SharedFileList migrated:")),
            ("out-of-order shared file list metadata", base + sharedFileList
                .replacingOccurrences(of: " SharedFileList migrated: true\n LaunchServices registered: false",
                                      with: " LaunchServices registered: false\n SharedFileList migrated: true")),
            ("unrecognized payload summary", base + "Loaded servicemanagement payload UUIDs:\n"),
            ("scope missing Items", base + emptyForeign.replacingOccurrences(of: " Items:\n", with: "")),
            ("incomplete empty Items section", base + String(emptyForeign.dropLast()))
        ]
        for (name, text) in cases {
            XCTAssertThrowsError(try absent(text), name)
        }
        XCTAssertThrowsError(try inspect(base, ownerUID: 0))
    }

    func testCoverageUsesTheRequestingUID() throws {
        let text = section(-2, [Record()]) + section(0, [Record()]) + section(700, [Record()])
        XCTAssertEqual(try inspect(text, ownerUID: 700).absentServices, all)
        XCTAssertThrowsError(try absent(text))
    }

    func testUnrecognizedMalformedOrPartialRecordsWithholdAllProofs() {
        let base = inventory()
        let extra = section(502, [Record(embedded: ["8.com.example.agent", "16.ai.nightr.powerhelper"]), Record()])
        let duplicateUUID = extra.replacingOccurrences(of: recordUUID(502, 2), with: recordUUID(502, 1).lowercased())
        for (name, suffix) in [
            ("duplicate record UUID", duplicateUUID),
            ("duplicate record number", extra.replacingOccurrences(of: " #2:\n", with: " #1:\n")),
            ("skipped record number", extra.replacingOccurrences(of: " #2:\n", with: " #3:\n")),
            ("unknown record field", extra + "           New option: ai.nightr.agent\n"),
            ("duplicate record field", extra + "           Generation: 0\n"),
            ("missing required field", extra.replacingOccurrences(of: "           Generation: 0\n", with: "")),
            ("partial final record", extra + " #3:\n                 UUID: "),
            ("unterminated line", extra.trimmingCharacters(in: .newlines)),
            ("partial nested record", extra.replacingOccurrences(of: "    #2: 16.ai.nightr.powerhelper\n", with: "    #2: \n")),
            ("skipped nested number", extra.replacingOccurrences(of: "    #2:", with: "    #3:")),
            ("duplicate nested number", extra.replacingOccurrences(of: "    #2:", with: "    #1:")),
            ("malformed type", section(502, [Record(type: "unknown (0x3")])),
            ("invalid bundle list", section(502, [Record(associated: "[ ai.nightr.app, ]")])),
            ("unsupported URL", section(502, [Record(url: "not a local URL")])),
            ("nonlocal file URL", section(502, [Record(url: "file://server/Applications/Nightr.app")])),
            ("invalid URL escaping", section(502, [Record(url: "file:///Applications/%ZZightr.app")])),
            ("unresolved path traversal", section(502, [Record(url: "file:///Applications/Other/../Nightr.app")]))
        ] {
            XCTAssertThrowsError(try absent(base + suffix), name)
        }
    }

    func testRejectsUnsupportedEncodingControlsAndUnboundedInput() {
        let text = inventory()
        let bytes = Data(text.utf8)
        for data in [
            Data(),
            Data([0xff]) + bytes,
            Data([0xef, 0xbb, 0xbf]) + bytes,
            Data([0x00]) + bytes,
            Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8),
            Data(text.utf8) + Data(repeating: 0x0a, count: 2 * 1024 * 1024),
            Data(text.utf8) + Data(repeating: 0x0a, count: 16_384),
            Data(inventory(ownerRecords: [Record(name: String(repeating: "n", count: 8_192))]).utf8)
        ] {
            XCTAssertThrowsError(try UninstallBackgroundItemInventory.inspect(data, ownerUID: 501))
        }
    }

    func testRecordCoverageReliesOnAppleCompletingTheDump() throws {
        let base = section(-2, [Record()]) + section(0, [Record()])
        let app = Record(type: "app (0x2)", identifier: "2.ai.nightr.app")
        XCTAssertEqual(try absent(base + section(501, [Record(), app])), [.loginAgent, .powerHelper])
        // There is no count or footer with which to detect a whole omitted
        // record, or a whole omitted section for an additional account.
        XCTAssertEqual(try absent(base + section(501, [Record()])), all)
        XCTAssertEqual(try absent(base + section(501, [Record()]) + section(502, [app])), [.loginAgent, .powerHelper])
    }

    private func absent(_ text: String) throws -> Set<UninstallServiceKind> {
        try inspect(text).absentServices
    }

    private func inspect(_ text: String, ownerUID: UInt32 = 501) throws -> UninstallBackgroundItemInventory {
        try UninstallBackgroundItemInventory.inspect(Data(text.utf8), ownerUID: ownerUID)
    }

    private var backgroundActivity: Record {
        Record(name: "Nightr - background tasks", type: "background tasks (0x2000)",
               identifier: "8192.ai.nightr.app", parent: "2.ai.nightr.app",
               disposition: "[enabled, disallowed, notified] (0x9)", flags: nil, lastUse: "2028-03-01 13:05:26+01:00")
    }

    private func inventory(ownerRecords: [Record] = [Record()]) -> String {
        section(-2, [Record()]) + section(0, [Record()]) + section(501, ownerRecords)
    }

    private func section(_ uid: Int, _ records: [Record], uuid: String? = nil,
                         migrated: Bool? = true, shared: Bool? = nil, registered: Bool? = false) -> String {
        var header = ["========================", " Records for UID \(uid) : \(uuid ?? scopeUUID(uid))",
                      "========================", ""]
        if let migrated { header.append(" ServiceManagement migrated: \(migrated)") }
        if let shared { header.append(" SharedFileList migrated: \(shared)") }
        if let registered { header.append(" LaunchServices registered: \(registered)") }
        if migrated != nil || shared != nil || registered != nil { header.append("") }
        header += [" Items:", "", ""]
        return header.joined(separator: "\n") + records.enumerated().map { index, record in
            record.text(index + 1, uuid: recordUUID(uid, index + 1))
        }.joined()
    }

    private var payloadTrailer: String {
        """
        ========================

         MDM Payload UUIDs:

           1: 1CD802D2-EBC8-416C-8D85-79F125671113
           2: A67DB6D6-9EB2-4DDC-A7D2-EBE8CFD136DB

        """ + "\n"
    }

    private func requirement(_ id: String) -> String {
        "identifier \"\(id)\" and anchor apple generic" +
            " and certificate 1[field.1.2.3.4.5] /* exists */ and certificate leaf[subject.OU] = P9Q8R7S6T5"
    }

    private func rootCertificateRequirement(_ id: String) -> String {
        "identifier \"\(id)\" and certificate root = H\"0123456789abcdef0123456789abcdef01234567\""
    }

    private func developmentRequirement(_ id: String) -> String {
        "identifier \"\(id)\" and anchor apple generic" +
            " and certificate leaf[subject.CN] = \"Apple Development: Example Person, QA (P9Q8R7S6T5)\"" +
            " and certificate 1[field.1.2.3.4.6] /* exists */"
    }

    private func scopeUUID(_ uid: Int) -> String {
        switch uid {
        case -2: return "FFFFFFFF-0000-0000-0000-0000000000FE"
        case 0: return "FFFFFFFF-0000-0000-0000-000000000000"
        default: return String(format: "ABCD0000-0000-4000-8000-%012d", uid)
        }
    }

    private func recordUUID(_ uid: Int, _ index: Int) -> String {
        String(format: "ED1A0000-0000-4000-8000-%012d", (uid + 2) * 100 + index)
    }

    private struct Record {
        var name = "Example item"
        var type = "developer (0x20)"
        var identifier = "Example Developer"
        var url = "(null)"
        var team: String?
        var executable: String?
        var bundle: String?
        var associated: String?
        var parent: String?
        var embedded: [String] = []
        var disposition = "[enabled, allowed, visible, notified] (0xb)"
        var flags: String? = "[  ] (0)"
        var lastUse: String?
        var generation = 0

        func text(_ number: Int, uuid: String) -> String {
            let fields: [(String, String?)] = [
                ("UUID", uuid), ("Name", name), ("Developer Name", "Example Developer"),
                ("Team Identifier", team), ("Type", type), ("Flags", flags), ("Disposition", disposition),
                ("Identifier", identifier), ("URL", url), ("Executable Path", executable), ("Generation", String(generation)),
                ("Bundle Identifier", bundle), ("Assoc. Bundle IDs", associated), ("Parent Identifier", parent)
            ]
            var lines = [" #\(number):"]
            for (label, value) in fields {
                guard let value else { continue }
                lines.append(String(repeating: " ", count: 21 - label.count) + "\(label): \(value)")
            }
            if !embedded.isEmpty {
                lines.append("  Embedded Item Identifiers:")
                for (index, identifier) in embedded.enumerated() {
                    lines.append("    #\(index + 1): \(identifier)")
                }
            }
            if let lastUse { lines.append("             Last Use: \(lastUse)") }
            return lines.joined(separator: "\n") + "\n\n"
        }
    }
}
