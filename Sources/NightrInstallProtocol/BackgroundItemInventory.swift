import Foundation

public enum UninstallServiceKind: String, CaseIterable, Codable, Hashable {
    case menuBarApp, loginAgent, powerHelper
}

public struct UninstallBackgroundItemInventory {
    public let absentServices: Set<UninstallServiceKind>
    public let otherUserServices: Set<UninstallServiceKind>
    public let registeredServices: Set<UninstallServiceKind>

    public init(absentServices: Set<UninstallServiceKind>, otherUserServices: Set<UninstallServiceKind>,
                registeredServices: Set<UninstallServiceKind> = []) {
        self.absentServices = absentServices
        self.otherUserServices = otherUserServices
        self.registeredServices = registeredServices
    }

    /// Inspect complete stdout from a successful, silent-on-stderr root invocation
    /// of Apple's `sfltool dumpbtm`. A format error withholds all absence proofs.
    /// The dump has no record counts or end marker: coverage of the expected UID
    /// sections does not verify that the tool emitted every record or account.
    public static func inspect(_ data: Data, ownerUID: UInt32) throws -> Self {
        guard ownerUID != 0 else { throw InstallGuardError.invalidRequest }
        let owner = Int64(ownerUID)
        var inventory = try BackgroundItemDump(data)
        var scopes: Set<Int64> = []
        var scopeUUIDs: Set<UUID> = []
        var absent = Set(UninstallServiceKind.allCases)
        var otherUsers: Set<UninstallServiceKind> = []
        var registered: Set<UninstallServiceKind> = []
        while !inventory.isEmpty {
            try inventory.readDivider()
            if inventory.isAtPayloadHeading {
                try inventory.readPayloadUUIDs()
                break
            }
            let (uid, uuid) = try inventory.readScope()
            guard scopes.insert(uid).inserted, scopeUUIDs.insert(uuid).inserted else {
                throw InstallGuardError.systemFailure
            }
            var recordUUIDs: Set<UUID> = []
            var scope = BackgroundItemEvidence()
            while !inventory.isAtScopeEnd {
                try inventory.expect(" #\(recordUUIDs.count + 1):")
                let record = try inventory.readRecord(systemScope: uid <= 0)
                guard recordUUIDs.insert(record.uuid).inserted else { throw InstallGuardError.systemFailure }
                scope.formUnion(record.evidence)
            }
            let (services, registrations) = scope.projections
            absent.subtract(services)
            if uid > 0, uid != owner { otherUsers.formUnion(services) }
            registered.formUnion(registrations)
        }
        guard scopes.isSuperset(of: [-2, 0, owner]) else { throw InstallGuardError.systemFailure }
        return Self(absentServices: absent, otherUserServices: otherUsers, registeredServices: registered)
    }
}

private struct BackgroundItemEvidence {
    var conflicts: Set<UninstallServiceKind> = []
    var registered: Set<UninstallServiceKind> = []
    var declarations: Set<ChildLink> = []
    var tombstones: Set<ChildLink> = []
    var pendingSystemApps: Set<ChildLink> = []
    var possibleHelpers: Set<ChildLink> = []

    // Reconcile declarations only within this UID, preserving independent
    // registration and conflict evidence.
    var projections: (possible: Set<UninstallServiceKind>, registered: Set<UninstallServiceKind>) {
        let tombstonesByParent = Dictionary(grouping: tombstones, by: \.identity)
        var possible = conflicts
        for declaration in declarations {
            let resolved = tombstonesByParent[declaration.identity]?.contains { declaration.isCompatible(with: $0) } == true
            if !resolved { possible.insert(declaration.identity.service) }
        }
        var registrations = registered
        let helpersByParent = Dictionary(grouping: possibleHelpers, by: \.identity)
        for app in pendingSystemApps {
            // A compatible tombstone resolves both the container attribution
            // and its helper declaration. Other helpers resolve only the former.
            if tombstonesByParent[app.identity]?.contains(where: { app.isCompatible(with: $0) }) == true { continue }
            possible.insert(app.identity.service)
            let hasHelper = helpersByParent[app.identity]?.contains { app.isCompatible(with: $0) } == true
            if !hasHelper {
                possible.insert(.menuBarApp)
                registrations.insert(.menuBarApp)
            }
        }
        return (possible, registrations)
    }

    mutating func formUnion(_ record: Self) {
        conflicts.formUnion(record.conflicts)
        registered.formUnion(record.registered)
        declarations.formUnion(record.declarations)
        tombstones.formUnion(record.tombstones)
        pendingSystemApps.formUnion(record.pendingSystemApps)
        possibleHelpers.formUnion(record.possibleHelpers)
    }

    struct ChildLink: Hashable {
        struct Identity: Hashable {
            let service: UninstallServiceKind
            let parent: String
        }

        let identity: Identity
        let parentRole: UInt16?
        let team: String?

        init(_ service: UninstallServiceKind, parent: String, parentRole: UInt16?, team: String?) {
            identity = Identity(service: service, parent: parent)
            self.parentRole = parentRole
            self.team = team
        }

        func isCompatible(with child: Self) -> Bool {
            (child.parentRole == nil || child.parentRole == parentRole) &&
                (team == nil || child.team == nil || team == child.team)
        }
    }
}

private struct BackgroundItemDump {
    private static let divider = "========================"
    private static let embeddedHeading = "  Embedded Item Identifiers:"
    private static let payloadHeading = " MDM Payload UUIDs:"
    private var rows: ArraySlice<Substring>

    var isEmpty: Bool { rows.isEmpty }
    var isAtScopeEnd: Bool { rows.first.map { $0 == Self.divider } ?? true }
    var isAtPayloadHeading: Bool { rows.first.map { $0 == Self.payloadHeading } ?? false }

    init(_ data: Data) throws {
        guard data.count <= 2 * 1024 * 1024, data.last == 0x0a,
              let text = String(data: data, encoding: .utf8), text.utf8.count == data.count,
              !text.unicodeScalars.contains(where: Self.unsupportedCharacter) else {
            throw InstallGuardError.systemFailure
        }
        let lines = text.split(separator: "\n", maxSplits: 16_384, omittingEmptySubsequences: false)
        guard lines.count <= 16_384, lines.allSatisfy({ $0.utf8.count <= 8_192 }) else {
            throw InstallGuardError.systemFailure
        }
        // The final split element is the position after the last newline, not
        // a blank row emitted by the tool.
        rows = lines.dropLast()
        skipBlankRows()
    }

    mutating func readDivider() throws {
        try expect(Self.divider)
    }

    mutating func readScope() throws -> (Int64, UUID) {
        let header = try take()
        let prefix = " Records for UID "
        guard header.hasPrefix(prefix) else { throw InstallGuardError.systemFailure }
        let scope = header.dropFirst(prefix.count)
        guard let delimiter = scope.range(of: " : ") else { throw InstallGuardError.systemFailure }
        let uidText = scope[..<delimiter.lowerBound]
        guard let uid = Int64(uidText), String(uid) == uidText,
              uid == -2 || (0...Int64(UInt32.max)).contains(uid) else {
            throw InstallGuardError.systemFailure
        }
        let uuid = try Self.uuid(scope[delimiter.upperBound...])
        try readDivider()
        let hasMigrationStatus = try readOptionalBoolean(" ServiceManagement migrated:")
        let hasSharedFileListStatus = try readOptionalBoolean(" SharedFileList migrated:")
        let hasLaunchServicesStatus = try readOptionalBoolean(" LaunchServices registered:")
        guard hasMigrationStatus || (!hasSharedFileListStatus && !hasLaunchServicesStatus) else {
            throw InstallGuardError.systemFailure
        }
        let followedByBlank = rows.dropFirst().first?.isEmpty == true
        try expect(" Items:")
        // Apple prints a blank row for an explicitly empty Items section.
        guard !isAtScopeEnd || followedByBlank else { throw InstallGuardError.systemFailure }
        return (uid, uuid)
    }

    mutating func readPayloadUUIDs() throws {
        try expect(Self.payloadHeading)
        var payloads: Set<UUID> = []
        while !isEmpty {
            let row = try take()
            let prefix = "   \(payloads.count + 1): "
            guard row.hasPrefix(prefix), payloads.insert(try Self.uuid(row.dropFirst(prefix.count))).inserted else {
                throw InstallGuardError.systemFailure
            }
        }
        guard !payloads.isEmpty else { throw InstallGuardError.systemFailure }
    }

    mutating func readRecord(systemScope: Bool) throws -> (uuid: UUID, evidence: BackgroundItemEvidence) {
        var fields: [Field: String] = [:]
        var embedded: [String]?
        var hasPaddedFields = false
        while !isAtScopeEnd, let next = rows.first, !next.hasPrefix(" #") {
            let row = try take()
            if row == Self.embeddedHeading {
                guard embedded == nil else { throw InstallGuardError.systemFailure }
                embedded = try readEmbeddedIdentifiers()
                continue
            }
            guard let colon = row.firstIndex(of: ":"), row.distance(from: row.startIndex, to: colon) == 21,
                  row[colon...].hasPrefix(": "),
                  let field = Field(rawValue: String(row[..<colon].drop(while: { $0 == " " }))),
                  fields[field] == nil else { throw InstallGuardError.systemFailure }
            let text = row[colon...].dropFirst(2)
            let value = text.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, field != .lastUse || Self.validLastUse(text) else {
                throw InstallGuardError.systemFailure
            }
            if value != text { hasPaddedFields = true }
            fields[field] = value
        }
        guard let uuid = fields[.uuid], fields[.name] != nil, fields[.developerName] != nil,
              let type = fields[.type], let disposition = fields[.disposition],
              let identifier = fields[.identifier], identifier != "(null)", fields[.url] != nil,
              let generation = fields[.generation], let number = UInt64(generation), String(number) == generation
        else { throw InstallGuardError.systemFailure }
        if let team = fields[.teamIdentifier], team != "(null)", !InstallPolicy.validTeam(team) {
            throw InstallGuardError.systemFailure
        }
        if let flags = fields[.flags] { _ = try Self.list(Self.taggedValue(flags).label) }
        let role = try Role.read(type)
        let recordUUID = try Self.uuid(uuid[...])
        if !hasPaddedFields, embedded == nil, try Self.isBackgroundActivity(fields, disposition: disposition) {
            return (recordUUID, BackgroundItemEvidence())
        }
        let state = try Self.dispositionState(disposition)
        return (recordUUID,
                try Self.evidence(for: fields, identifier: ItemIdentifier(identifier), embedded: embedded ?? [],
                                  role: role, state: state, systemScope: systemScope))
    }

    mutating func expect(_ expected: String) throws {
        guard try take() == expected else { throw InstallGuardError.systemFailure }
    }

    private mutating func take() throws -> Substring {
        guard let row = rows.popFirst() else { throw InstallGuardError.systemFailure }
        skipBlankRows()
        return row
    }

    private mutating func skipBlankRows() {
        while rows.first?.isEmpty == true { rows.removeFirst() }
    }

    private mutating func readOptionalBoolean(_ label: String) throws -> Bool {
        guard rows.first?.hasPrefix(label) == true else { return false }
        let row = try take()
        guard row == "\(label) true" || row == "\(label) false" else { throw InstallGuardError.systemFailure }
        return true
    }

    private mutating func readEmbeddedIdentifiers() throws -> [String] {
        var identifiers: [String] = []
        while rows.first?.hasPrefix("    #") == true {
            let row = try take()
            let prefix = "    #\(identifiers.count + 1): "
            guard row.hasPrefix(prefix) else { throw InstallGuardError.systemFailure }
            let identifier = String(row.dropFirst(prefix.count))
            guard !Self.comparisonIdentity(identifier).trimmingCharacters(in: .whitespaces).isEmpty else {
                throw InstallGuardError.systemFailure
            }
            identifiers.append(identifier)
        }
        guard !identifiers.isEmpty else { throw InstallGuardError.systemFailure }
        return identifiers
    }

    private static func uuid(_ value: Substring) throws -> UUID {
        guard value.utf8.count == 36, let uuid = UUID(uuidString: String(value)),
              uuid.uuidString.lowercased() == value.lowercased() else { throw InstallGuardError.systemFailure }
        return uuid
    }

    private static func validLastUse(_ value: Substring) -> Bool {
        if value == "(null)" { return true }
        let timestamp = #/([0-9]{4})-([0-9]{2})-([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})(?:Z|[+-]([0-9]{2}):([0-9]{2}))/#
        guard let match = value.wholeMatch(of: timestamp) else { return false }
        let (_, year, month, day, hour, minute, second, zoneHour, zoneMinute) = match.output
        if let zoneHour, let zoneMinute {
            guard let hours = Int(zoneHour), let minutes = Int(zoneMinute),
                   minutes < 60, hours < 14 || (hours == 14 && minutes == 0) else { return false }
        }
        let components = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .gmt,
                                        year: Int(year), month: Int(month), day: Int(day),
                                        hour: Int(hour), minute: Int(minute), second: Int(second))
        return components.year != 0 && components.isValidDate
    }

    private static func taggedValue(_ value: String, allowsDecimal: Bool = false)
        throws -> (label: Substring, number: UInt64) {
        guard value.hasSuffix(")"), let delimiter = value.range(of: " (", options: .backwards) else {
            throw InstallGuardError.systemFailure
        }
        let label = value[..<delimiter.lowerBound]
        let digits = value[delimiter.upperBound...].dropLast()
        if digits == "0" { return (label, 0) }
        if allowsDecimal, let number = UInt64(digits), String(number) == digits { return (label, number) }
        let hex = digits.dropFirst(2)
        guard digits.hasPrefix("0x"), hex.first != "+", hex.first != "-", let number = UInt64(hex, radix: 16)
        else { throw InstallGuardError.systemFailure }
        return (label, number)
    }

    private enum DispositionState {
        case disabled, enabled, disabledPending, pending, uncertain

        var isPositive: Bool { self == .enabled || self == .disabledPending || self == .pending }
    }

    private static func dispositionState(_ value: String) throws -> DispositionState {
        let (label, bits) = try taggedValue(value, allowsDecimal: true)
        let pendingSuffix = " (pending authorization)"
        let pending = label.hasSuffix(pendingSuffix)
        let words = try list(pending ? label.dropLast(pendingSuffix.count) : label)
        guard !words.isEmpty else { throw InstallGuardError.systemFailure }

        let enabled: UInt64 = 0x1, allowed: UInt64 = 0x2, notified: UInt64 = 0x8, approval: UInt64 = 0x10
        let actual = Set(words)
        let isEnabled = bits & enabled != 0
        if isEnabled, actual.contains("enabled"), !actual.contains("disabled") { return .enabled }

        let approvalReported = pending || bits & approval != 0
        let expected: Set<String> = ["disabled", "visible", bits & allowed == 0 ? "disallowed" : "allowed",
                                     bits & notified == 0 ? "not notified" : "notified"]
        if !isEnabled, bits & ~(allowed | notified | approval) == 0,
           actual.contains("disabled"), actual.count == words.count, actual.isSubset(of: expected) {
            return approvalReported ? .disabledPending : .disabled
        }
        // Ancillary flags don't cancel an affirmative approval marker, but
        // such a record cannot supply disabled or pending-container evidence.
        if approvalReported, !actual.contains(isEnabled ? "disabled" : "enabled") { return .pending }
        return .uncertain
    }

    private static func list(_ value: Substring) throws -> [String] {
        guard value.hasPrefix("["), value.hasSuffix("]") else { throw InstallGuardError.systemFailure }
        let contents = value.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        if contents.isEmpty { return [] }
        let elements = contents.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard elements.allSatisfy({ !$0.isEmpty && !$0.contains("[") && !$0.contains("]") }) else {
            throw InstallGuardError.systemFailure
        }
        return elements
    }

    private static func isIdentifierToken(_ value: String) -> Bool {
        let identifier = comparisonIdentity(value)
        return !identifier.isEmpty && identifier.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 64 || $0 == 95 // "-", ".", "@", "_"
        }
    }

    private static func unsupportedCharacter(_ character: Unicode.Scalar) -> Bool {
        character != "\n" &&
            (character.properties.generalCategory == .control || CharacterSet.newlines.contains(character))
    }

    private static func comparisonIdentity(_ value: String) -> String {
        // Never normalize a structural row. Ignore invisible formatting only
        // when comparing identity values, so it cannot mask a known service.
        let scalars = value.unicodeScalars
        func isFormatting(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint
        }
        guard scalars.contains(where: isFormatting) else { return value }
        return String(String.UnicodeScalarView(scalars.filter { !isFormatting($0) }))
    }

    private enum Field: String {
        case uuid = "UUID"
        case name = "Name"
        case developerName = "Developer Name"
        case teamIdentifier = "Team Identifier"
        case type = "Type"
        case flags = "Flags"
        case disposition = "Disposition"
        case identifier = "Identifier"
        case url = "URL"
        case executablePath = "Executable Path"
        case generation = "Generation"
        case lastUse = "Last Use"
        case bundleIdentifier = "Bundle Identifier"
        case associatedBundleIDs = "Assoc. Bundle IDs"
        case parentIdentifier = "Parent Identifier"
    }

    private enum Role: UInt16, CaseIterable {
        case userItem = 1, app = 2, loginItem = 4, agent = 8, daemon = 16, developer = 32
        case spotlight = 64, dockTile = 128, quickLook = 2048, systemExtension = 4096, backgroundTasks = 8192

        private static let legacy: UInt64 = 0x10000
        private static let curated: UInt64 = 0x80000

        init?(code: UInt64) {
            guard let base = UInt16(exactly: code & ~(Self.legacy | Self.curated)) else { return nil }
            self.init(rawValue: base)
        }

        static func read(_ description: String) throws -> Self? {
            let (label, number) = try taggedValue(description)
            // Known spellings must agree with their tag. An unfamiliar spelling
            // doesn't inherit the semantics of a coincidentally matching number.
            var base = label
            var modifiers: UInt64 = 0
            if base.hasPrefix("curated ") {
                base = base.dropFirst("curated ".count)
                modifiers |= Self.curated
            }
            if base.hasPrefix("legacy ") {
                base = base.dropFirst("legacy ".count)
                modifiers |= Self.legacy
            }
            if let role = allCases.first(where: { $0.label == base }) {
                guard number == UInt64(role.rawValue) | modifiers else { throw InstallGuardError.systemFailure }
                return role
            }
            guard label.wholeMatch(of: #/[A-Za-z][A-Za-z0-9-]*(?: [A-Za-z][A-Za-z0-9-]*)*/#) != nil else {
                throw InstallGuardError.systemFailure
            }
            return nil
        }

        var label: String {
            switch self {
            case .userItem: return "user item"
            case .app: return "app"
            case .loginItem: return "login item"
            case .agent: return "agent"
            case .daemon: return "daemon"
            case .developer: return "developer"
            case .spotlight: return "spotlight"
            case .dockTile: return "dock tile"
            case .quickLook: return "quicklook"
            case .systemExtension: return "system extension"
            case .backgroundTasks: return "background tasks"
            }
        }

        var service: UninstallServiceKind? {
            switch self {
            case .userItem, .app, .loginItem: return .menuBarApp
            case .agent: return .loginAgent
            case .daemon: return .powerHelper
            case .developer, .spotlight, .dockTile, .quickLook, .systemExtension, .backgroundTasks: return nil
            }
        }

        var tombstoneService: UninstallServiceKind? {
            switch self {
            case .app, .agent, .daemon: return service
            default: return nil
            }
        }
    }
}

private extension BackgroundItemDump {
    static let appID = "ai.nightr.app"
    static let agentLabel = "ai.nightr.agent"
    static let appPath = "/applications/nightr.app"
    static let helperLabel = UninstallHelperProof.label
    static let backgroundActivityID = "\(Role.backgroundTasks.rawValue).\(appID)"

    private static func isBackgroundActivity(_ fields: [Field: String], disposition: String) throws -> Bool {
        // macOS 27 reports activity alongside the app's separate login
        // record. Its alert flag does not describe a service registration.
        guard fields[.type] == "background tasks (0x2000)",
              fields[.identifier] == backgroundActivityID, fields[.parentIdentifier] == "\(Role.app.rawValue).\(appID)",
              fields[.url] == "(null)",
              fields[.bundleIdentifier, default: "(null)"] == "(null)",
              fields[.executablePath, default: "(null)"] == "(null)",
              fields[.associatedBundleIDs] == nil else { return false }
        let (label, bits) = try taggedValue(disposition, allowsDecimal: true)
        let enabled: UInt64 = 0x1, allowed: UInt64 = 0x2, notified: UInt64 = 0x8, alerted: UInt64 = 0x20
        guard bits & enabled != 0, bits & ~(enabled | allowed | notified | alerted) == 0,
              label.hasSuffix("]") else { return false }
        var expected: Set<String> = ["enabled", bits & allowed == 0 ? "disallowed" : "allowed",
                                     bits & notified == 0 ? "not notified" : "notified"]
        if bits & alerted != 0 { expected.insert("alerted") }
        let words = try list(label)
        guard words.count == expected.count, Set(words) == expected else { return false }
        return ![Field.name, .developerName, .flags].compactMap { fields[$0] }
            .contains { ItemIdentifier.mentionsNightr($0, includesAppFamily: true) }
    }

    private static func evidence(for fields: [Field: String], identifier: ItemIdentifier, embedded: [String],
                                 role: Role?, state: DispositionState, systemScope: Bool) throws -> BackgroundItemEvidence {
        let all = Set(UninstallServiceKind.allCases)
        let attributed: Set<UninstallServiceKind> = role?.service.map { [$0] } ?? all
        var matches: Set<UninstallServiceKind> = []
        let associated = try fields[.associatedBundleIDs].map { try list($0[...]) } ?? []
        let bundles = [fields[.bundleIdentifier]].compactMap { $0 }.filter { $0 != "(null)" } + associated
        guard bundles.allSatisfy(isIdentifierToken) else { throw InstallGuardError.systemFailure }
        let parent = try fields[.parentIdentifier].map(ItemIdentifier.init)
        let references = try bundles.map(ItemIdentifier.init) + [parent].compactMap { $0 }
        let teams = Set([fields[.teamIdentifier], identifier.team, parent?.team].compactMap { $0 }.filter { $0 != "(null)" })

        // A helper can refer to its owning app without registering that app at
        // login. Use the containing record's role for those attributions.
        for reference in references {
            guard let service = try reference.referencedService() else { continue }
            matches.formUnion(service == .menuBarApp ? attributed : [service])
            if let prefix = reference.prefix, prefix != service { matches.insert(prefix) }
            if reference.hasUnknownServiceRole { matches.formUnion(all) }
        }
        // A manually added user item can identify itself by path or file URL.
        let ownService = try identifier.referencedService()
        if let service = ownService {
            // For an agent or daemon, the app identity can be its attribution. An
            // explicit app role prefix is additional evidence about the app.
            if service == .menuBarApp {
                matches.formUnion(attributed)
            } else {
                matches.insert(service)
                if let service = role?.service { matches.insert(service) }
            }
            if let prefix = identifier.prefix { matches.insert(prefix) }
            if identifier.hasUnknownServiceRole { matches.formUnion(all) }
        } else if role == .userItem, !identifier.isOpaque, identifier.path == nil,
                  !isIdentifierToken(String(identifier.value)) {
            throw InstallGuardError.systemFailure
        }
        for field in [Field.url, .executablePath] {
            guard let value = fields[field], value != "(null)" else { continue }
            let path = try normalizedPath(value, isURL: field == .url)
            guard let service = pathService(path) else { continue }
            if service == .menuBarApp {
                matches.formUnion(attributed)
            } else {
                matches.insert(service)
                if let recordService = role?.service { matches.insert(recordService) }
            }
        }
        let activityContainer = role == .app && identifier.exactRegistration == .menuBarApp &&
            matches == [.menuBarApp] && teams.count <= 1
        let children = try embedded.filter { !activityContainer || $0 != backgroundActivityID }.map { value in
            let reference = try ItemIdentifier(value)
            return (reference: reference, service: try reference.referencedService())
        }
        let hasOpaqueRequirement = identifier.isOpaque || references.contains(where: \.isOpaque) ||
            children.contains { $0.reference.isOpaque }
        guard let role, !hasOpaqueRequirement else {
            // Unknown roles and opaque requirements can only be ignored in
            // fully parsed records whose identities and paths are unrelated.
            let includesAppFamily = role == nil || role == .backgroundTasks || role == .dockTile
            guard matches.isEmpty, !children.contains(where: { $0.service != nil }),
                  !fields.values.contains(where: { ItemIdentifier.mentionsNightr($0, includesAppFamily: includesAppFamily) }),
                  !embedded.contains(where: { ItemIdentifier.mentionsNightr($0, includesAppFamily: includesAppFamily) }),
                  fields[.name].map({ comparisonIdentity($0).lowercased() }) != "nightr" else {
                throw InstallGuardError.systemFailure
            }
            return BackgroundItemEvidence()
        }
        // A system app can carry its helper's pending approval. Defer this
        // exact pair to scope reconciliation against a separate helper row.
        if systemScope, role == .app, state == .disabledPending, identifier.exactRegistration == .menuBarApp,
           matches == [.menuBarApp], children.count == 1, let child = children.first?.reference,
           child.exactRegistration == .powerHelper, let name = identifier.attributionName {
            let childTeams = teams.union([child.team].compactMap { $0 })
            if childTeams.count <= 1 {
                let link = BackgroundItemEvidence.ChildLink(.powerHelper, parent: name, parentRole: role.rawValue,
                                                            team: childTeams.first)
                return BackgroundItemEvidence(pendingSystemApps: [link])
            }
        }
        var record = BackgroundItemEvidence(conflicts: matches)
        var dormant: UninstallServiceKind?
        if let direct = ownService, role.service == direct, identifier.canDescribe(role) {
            if state.isPositive {
                record.registered.insert(direct)
            }
            if role.tombstoneService == direct, identifier.exactRegistration == direct, matches == [direct],
               teams.count <= 1 {
                let link = parent.flatMap { parent in
                    parent.attributionName.map {
                        BackgroundItemEvidence.ChildLink(direct, parent: $0, parentRole: parent.roleCode, team: teams.first)
                    }
                }
                if state == .disabled {
                    dormant = direct
                    record.conflicts.remove(direct)
                    if let link { record.tombstones.insert(link) }
                } else if systemScope, direct == .powerHelper, let link {
                    record.possibleHelpers.insert(link)
                }
            }
        }
        // A disabled container can still declare an active child. Only an
        // exact declaration backed by a separate tombstone with compatible
        // parent and signing attribution can be cleared.
        for (reference, child) in children {
            guard let service = child else { continue }
            let childTeams = teams.union([reference.team].compactMap { $0 })
            if state == .disabled, reference.exactRegistration == service, dormant != service,
               let name = identifier.attributionName, identifier.canDescribe(role), childTeams.count <= 1 {
                record.declarations.insert(.init(service, parent: name, parentRole: role.rawValue, team: childTeams.first))
            } else {
                record.conflicts.insert(reference.prefix ?? service)
                if service != .menuBarApp { record.conflicts.insert(service) }
                if reference.hasUnknownServiceRole { record.conflicts.formUnion(all) }
            }
        }
        if role == .backgroundTasks || role == .dockTile {
            // A related task or Dock plug-in does not establish which Nightr
            // registrations are absent, even if it has no standalone URL.
            if !record.projections.possible.isEmpty || identifier.value.hasPrefix(appID + ".") {
                record.conflicts.formUnion(all)
            }
        }
        return record
    }

    private static func pathService(_ path: String) -> UninstallServiceKind? {
        if path.hasSuffix("/library/launchagents/\(agentLabel).plist") {
            return .loginAgent
        }
        if path.hasSuffix("/library/launchdaemons/\(helperLabel).plist") ||
            path == "/library/privilegedhelpertools/\(helperLabel)" ||
            path == "/library/privilegedhelpertools/nightr-powerhelper" ||
            path == "/contents/macos/nightr-powerhelper" ||
            path == "\(appPath)/contents/macos/nightr-powerhelper" {
            return .powerHelper
        }
        // The app and the controller agent share the NightrApp executable.
        if path == appPath || path.hasPrefix(appPath + "/") || path == "/contents/macos/nightrapp" {
            return .menuBarApp
        }
        return nil
    }

    private struct ItemIdentifier {
        let value: Substring
        let isOpaque: Bool
        private let role: Role?
        let team: String?
        private let hasFormatting: Bool
        private let hasRolePrefix: Bool

        init(_ raw: String) throws {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            var value = trimmed[...]
            var opaque = false
            if Self.isRequirement(value) {
                if let alias = Self.requirementIdentifier(value) {
                    value = alias
                } else {
                    guard Self.isCompleteOpaqueRequirement(value), !Self.mentionsNightr(trimmed) else {
                        throw InstallGuardError.systemFailure
                    }
                    opaque = true
                }
            }
            let comparison = comparisonIdentity(String(value))
            hasFormatting = trimmed != raw || comparison.utf8.count != value.utf8.count
            let parts = Self.identifierParts(comparison[...])
            // Comparison-only normalization must not turn malformed raw
            // requirement syntax into a recognized alias.
            guard opaque || !Self.isRequirement(parts.value) else { throw InstallGuardError.systemFailure }
            self.value = parts.value
            isOpaque = opaque
            role = parts.role
            team = parts.team
            hasRolePrefix = parts.hasRolePrefix
        }

        private static func identifierParts(_ raw: Substring)
            -> (value: Substring, role: Role?, team: String?, hasRolePrefix: Bool) {
            var value = raw
            var role: Role?
            var rolePrefix = false
            if let dot = value.firstIndex(of: ".") {
                let code = value[..<dot]
                if !code.isEmpty, code.utf8.allSatisfy({ (48...57).contains($0) }), !InstallPolicy.validTeam(String(code)) {
                    rolePrefix = true
                    if let number = UInt64(code), String(number) == code {
                        role = Role(code: number)
                    }
                    value = value[value.index(after: dot)...]
                }
            }
            var team: String?
            if let dot = value.firstIndex(of: ".") {
                let candidate = String(value[..<dot])
                if InstallPolicy.validTeam(candidate) {
                    team = candidate
                    value = value[value.index(after: dot)...]
                }
            }
            return (value, role, team, rolePrefix)
        }

        private static let certificateClauses = #/
            (?:\x20+and\x20+certificate\x20+
                (?:
                    (?:[0-9]+|leaf)\[field\.[0-9]+(?:\.[0-9]+)+\]\x20+(?:exists|\/\*\x20+exists\x20+\*\/)
                    | leaf\[subject\.OU\]\x20*=\x20*(?:[A-Z0-9]{10}|"[A-Z0-9]{10}")
                    | leaf\[subject\.CN\]\x20*=\x20*"Apple\x20Development:\x20+[^"\\]+\x20+\([A-Z0-9]{10}\)"
                    | root\x20*=\x20*H"[0-9A-Fa-f]{40}"
                )
            )*
            /#

        private static func requirementIdentifier(_ expression: Substring) -> Substring? {
            // Extract only a single leading identity from recognized printed
            // forms. Certificate clauses are grammar, not evaluated predicates.
            let leadingAnchor = expression.prefixMatch(of: #/anchor\x20+apple\x20+generic\x20+and\x20+/#)
            let body = leadingAnchor.map { expression[$0.range.upperBound...] } ?? expression
            guard let id = body.prefixMatch(of: #/identifier\x20+"([^"\\]+)"/#),
                  isIdentifierToken(String(id.1)) else { return nil }
            let tail = body[id.range.upperBound...]
            if tail.isEmpty || tail.wholeMatch(of: #/\x20+and\x20+certificate\x20+root\x20*=\x20*H"[0-9A-Fa-f]{40}"/#) != nil {
                return id.1
            }
            if leadingAnchor != nil { return tail.wholeMatch(of: certificateClauses) != nil ? id.1 : nil }
            guard let anchor = tail.prefixMatch(of: #/\x20+and\x20+anchor\x20+apple\x20+generic/#),
                  tail[anchor.range.upperBound...].wholeMatch(of: certificateClauses) != nil else { return nil }
            return id.1
        }

        private static func isRequirement(_ value: Substring) -> Bool {
            value.firstMatch(of: #/(?:^|[ (])(?i:identifier)\x20*"/#) != nil ||
                value.prefixMatch(of: #/(?:\(\x20*)*(?:anchor\x20+(?:apple|trusted)\b|certificate\x20+(?:leaf|root|[0-9]+)\b|cdhash\x20+H"|(?:entitlement|info)\[|platform\x20*=|notarized\b)/#) != nil
        }

        private static func isCompleteOpaqueRequirement(_ value: Substring) -> Bool {
            // Boundaries only. New predicate content remains opaque; a
            // truncated quote, group, or conjunction still isn't a full value.
            var closers: [Character] = []
            var quoted = false
            var escaped = false
            for character in value {
                if quoted {
                    if escaped { escaped = false }
                    else if character == "\\" { escaped = true }
                    else if character == "\"" { quoted = false }
                } else {
                    switch character {
                    case "\"": quoted = true
                    case "(": closers.append(")")
                    case "[": closers.append("]")
                    case ")", "]":
                        guard closers.popLast() == character else { return false }
                    default: break
                    }
                }
            }
            return !quoted && closers.isEmpty && !value.hasSuffix(" and") && !value.hasSuffix(" or") && !value.hasSuffix("=")
        }

        static func mentionsNightr(_ raw: String, includesAppFamily: Bool = false) -> Bool {
            let text = comparisonIdentity(raw)
            guard text.lowercased().contains("nightr") || text.contains("%") else { return false }
            let words = #/[\p{L}\p{M}\p{N}._@-]+/#
            for match in text.matches(of: words) {
                let name = identifierParts(match.output).value
                if service(named: name) != nil || (includesAppFamily && name.hasPrefix(appID + ".")) { return true }
            }
            // Quoted paths can contain spaces; also inspect bare path/URL
            // tokens in opaque descriptions. Normalize only candidate values.
            let quoted = text.matches(of: #/"([^"\\]+)"/#).map(\.1)
            let bare = text.split { $0.isWhitespace || "\\\"'()[]{},;=<>?#".contains($0) }
            return (quoted + bare).contains { candidate in
                guard candidate.contains("/") || candidate.contains("%"),
                      let path = try? normalizedPath(String(candidate), isURL: true) else { return false }
                return pathService(path) != nil
            }
        }

        var service: UninstallServiceKind? {
            isOpaque ? nil : Self.service(named: value)
        }

        private static func service(named name: Substring) -> UninstallServiceKind? {
            switch name {
            case appID: return .menuBarApp
            case agentLabel: return .loginAgent
            case helperLabel: return .powerHelper
            default: return nil
            }
        }

        var prefix: UninstallServiceKind? { role?.service }
        var roleCode: UInt16? { role?.rawValue }
        var hasUnknownServiceRole: Bool { hasRolePrefix && prefix == nil }

        // A parent identifier may be a developer name, not a service label.
        var attributionName: String? {
            guard !isOpaque, !hasFormatting, !value.isEmpty, value != "(null)", !hasRolePrefix || role != nil
            else { return nil }
            return String(value)
        }

        func canDescribe(_ recordRole: Role) -> Bool {
            !hasRolePrefix || role == recordRole
        }

        var exactRegistration: UninstallServiceKind? {
            guard let service, !hasFormatting, !hasUnknownServiceRole,
                  role == nil || role?.tombstoneService == service else { return nil }
            return service
        }

        var path: String? {
            guard value.hasPrefix("/") || isBundleRelative(value) || value.prefix(5).lowercased() == "file:" else {
                return nil
            }
            return String(value)
        }

        func referencedService() throws -> UninstallServiceKind? {
            if isOpaque { return nil }
            if let service { return service }
            if let path { return pathService(try normalizedPath(path, isURL: true)) }
            guard !Self.mentionsNightr(String(value)) else {
                throw InstallGuardError.systemFailure
            }
            return nil
        }
    }

    // These are text aliases, not filesystem lookups. A record can remain in
    // the inventory after its bundle or executable was removed.
    static func normalizedPath(_ raw: String, isURL: Bool) throws -> String {
        let value = comparisonIdentity(raw)
        let path: String
        if value.lowercased().hasPrefix("file:") {
            path = try fileURLPath(value[...], allowBundleRelative: true)
        } else if isURL, let delimiter = value.range(of: " -- file:") {
            let base = try fileURLPath(value[delimiter.lowerBound...].dropFirst(" -- ".count))
            let relative = try decodedPath(value[..<delimiter.lowerBound])
            path = base + "/" + relative
        } else if isURL {
            path = try decodedPath(value[...])
            guard path.hasPrefix("/") || isBundleRelative(path[...]) else {
                throw InstallGuardError.systemFailure
            }
        } else {
            path = comparisonIdentity(value.removingPercentEncoding ?? value)
        }
        let components = path.split(separator: "/")
        guard !path.isEmpty, !components.contains(".."),
              !path.unicodeScalars.contains(where: { $0 == "\n" || unsupportedCharacter($0) }) else {
            throw InstallGuardError.systemFailure
        }
        let normalized = "/" + components.filter { $0 != "." }.joined(separator: "/").lowercased()
        let dataVolume = "/system/volumes/data"
        return normalized.hasPrefix(dataVolume + "/") ? String(normalized.dropFirst(dataVolume.count)) : normalized
    }

    static func isBundleRelative(_ path: Substring) -> Bool {
        path.hasPrefix("Contents/") || path.hasPrefix("./Contents/")
    }

    static func fileURLPath(_ url: Substring, allowBundleRelative: Bool = false) throws -> String {
        var path = url.dropFirst("file:".count)
        if path.hasPrefix("//") {
            let authorityAndPath = path.dropFirst(2)
            guard let slash = authorityAndPath.firstIndex(of: "/") else { throw InstallGuardError.systemFailure }
            let authority = authorityAndPath[..<slash].lowercased()
            guard authority.isEmpty || authority == "localhost" else { throw InstallGuardError.systemFailure }
            path = authorityAndPath[slash...]
        }
        guard !path.contains("?"), !path.contains("#") else {
            throw InstallGuardError.systemFailure
        }
        let decoded = try decodedPath(path)
        guard path.hasPrefix("/") || (allowBundleRelative && isBundleRelative(decoded[...])) else {
            throw InstallGuardError.systemFailure
        }
        return decoded
    }

    static func decodedPath(_ value: Substring) throws -> String {
        guard let path = String(value).removingPercentEncoding else { throw InstallGuardError.systemFailure }
        return comparisonIdentity(path)
    }
}
