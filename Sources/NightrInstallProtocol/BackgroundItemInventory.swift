import Foundation

public enum UninstallServiceKind: String, CaseIterable, Codable, Hashable {
    case menuBarApp, loginAgent, powerHelper
}

public enum UninstallBackgroundItemInventory {
    /// Inspect complete stdout from a successful, silent-on-stderr root invocation
    /// of Apple's `sfltool dumpbtm`. A format error withholds all absence proofs.
    /// The dump has no record counts or end marker: coverage of the expected UID
    /// sections does not verify that the tool emitted every record or account.
    public static func absentServices(in data: Data, ownerUID: UInt32) throws -> Set<UninstallServiceKind> {
        guard ownerUID != 0 else { throw InstallGuardError.invalidRequest }
        var inventory = try BackgroundItemDump(data)
        var scopes: Set<Int64> = []
        var scopeUUIDs: Set<UUID> = []
        var absent = Set(UninstallServiceKind.allCases)
        while !inventory.isEmpty {
            let (uid, uuid) = try inventory.readScope()
            guard scopes.insert(uid).inserted, scopeUUIDs.insert(uuid).inserted else {
                throw InstallGuardError.systemFailure
            }
            var recordUUIDs: Set<UUID> = []
            repeat {
                try inventory.expect(" #\(recordUUIDs.count + 1):")
                let record = try inventory.readRecord()
                guard recordUUIDs.insert(record.uuid).inserted else { throw InstallGuardError.systemFailure }
                absent.subtract(record.services)
            } while !inventory.isAtScopeEnd
        }
        guard scopes.isSuperset(of: [-2, 0, Int64(ownerUID)]) else { throw InstallGuardError.systemFailure }
        return absent
    }
}

private struct BackgroundItemDump {
    private static let divider = "========================"
    private static let embeddedHeading = "  Embedded Item Identifiers:"
    private var rows: ArraySlice<Substring>

    var isEmpty: Bool { rows.isEmpty }
    var isAtScopeEnd: Bool { rows.first.map { $0 == Self.divider } ?? true }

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
        rows = lines.filter { !$0.isEmpty }[...]
    }

    mutating func readScope() throws -> (Int64, UUID) {
        try expect(Self.divider)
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
        try expect(Self.divider)
        try readBoolean(" ServiceManagement migrated:")
        try readBoolean(" LaunchServices registered:")
        try expect(" Items:")
        return (uid, uuid)
    }

    mutating func readRecord() throws -> (uuid: UUID, services: Set<UninstallServiceKind>) {
        var fields: [Field: String] = [:]
        var embedded: [String]?
        while !isAtScopeEnd, let row = rows.first, !row.hasPrefix(" #") {
            rows.removeFirst()
            if row == Self.embeddedHeading {
                guard embedded == nil else { throw InstallGuardError.systemFailure }
                embedded = try readEmbeddedIdentifiers()
                continue
            }
            guard let colon = row.firstIndex(of: ":"), row.distance(from: row.startIndex, to: colon) == 21,
                  row[colon...].hasPrefix(": "),
                  let field = Field(rawValue: String(row[..<colon].drop(while: { $0 == " " }))),
                  fields[field] == nil else { throw InstallGuardError.systemFailure }
            let value = row[colon...].dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { throw InstallGuardError.systemFailure }
            fields[field] = value
        }
        guard let uuid = fields[.uuid], fields[.name] != nil, fields[.developerName] != nil,
              let type = fields[.type], let flags = fields[.flags], let disposition = fields[.disposition],
              let identifier = fields[.identifier], identifier != "(null)", fields[.url] != nil,
              let generation = fields[.generation], let number = UInt64(generation), String(number) == generation
        else { throw InstallGuardError.systemFailure }
        if let team = fields[.teamIdentifier], team != "(null)", !InstallPolicy.validTeam(team) {
            throw InstallGuardError.systemFailure
        }
        _ = try Self.list(Self.taggedValue(flags).label)
        guard try !Self.list(Self.taggedValue(disposition).label).isEmpty else {
            throw InstallGuardError.systemFailure
        }
        let role = try Role(type)
        return (try Self.uuid(uuid[...]), try Self.services(for: fields, embedded: embedded ?? [], role: role))
    }

    mutating func expect(_ expected: String) throws {
        guard try take() == expected else { throw InstallGuardError.systemFailure }
    }

    private mutating func take() throws -> Substring {
        guard let row = rows.popFirst() else { throw InstallGuardError.systemFailure }
        return row
    }

    private mutating func readBoolean(_ label: String) throws {
        let row = try take()
        guard row == "\(label) true" || row == "\(label) false" else { throw InstallGuardError.systemFailure }
    }

    private mutating func readEmbeddedIdentifiers() throws -> [String] {
        var identifiers: [String] = []
        while let row = rows.first, row.hasPrefix("    #") {
            rows.removeFirst()
            let prefix = "    #\(identifiers.count + 1): "
            guard row.hasPrefix(prefix) else { throw InstallGuardError.systemFailure }
            let identifier = String(row.dropFirst(prefix.count))
            guard Self.isIdentifierToken(identifier) else { throw InstallGuardError.systemFailure }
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

    private static func taggedValue(_ value: String) throws -> (label: Substring, number: UInt64) {
        guard value.hasSuffix(")"), let delimiter = value.range(of: " (", options: .backwards) else {
            throw InstallGuardError.systemFailure
        }
        let digits = value[delimiter.upperBound...].dropLast()
        if digits == "0" { return (value[..<delimiter.lowerBound], 0) }
        let hex = digits.dropFirst(2)
        guard digits.hasPrefix("0x"), hex.first != "+", hex.first != "-", let number = UInt64(hex, radix: 16)
        else { throw InstallGuardError.systemFailure }
        return (value[..<delimiter.lowerBound], number)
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
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95 // "-", ".", "_"
        }
    }

    private static func unsupportedCharacter(_ character: Unicode.Scalar) -> Bool {
        character != "\n" &&
            (CharacterSet.controlCharacters.contains(character) || CharacterSet.newlines.contains(character))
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
        case bundleIdentifier = "Bundle Identifier"
        case associatedBundleIDs = "Assoc. Bundle IDs"
        case parentIdentifier = "Parent Identifier"
    }

    private enum Role: UInt16 {
        case app = 2, loginItem = 4, agent = 8, daemon = 16, developer = 32
        case spotlight = 64, quickLook = 2048, systemExtension = 4096

        init(_ description: String) throws {
            let (label, number) = try taggedValue(description)
            // The high bits describe modifiers (for example, legacy daemon).
            guard let role = Self(rawValue: UInt16(truncatingIfNeeded: number)),
                  label == role.label || label.hasSuffix(" " + role.label) else {
                throw InstallGuardError.systemFailure
            }
            self = role
        }

        var label: String {
            switch self {
            case .app: return "app"
            case .loginItem: return "login item"
            case .agent: return "agent"
            case .daemon: return "daemon"
            case .developer: return "developer"
            case .spotlight: return "spotlight"
            case .quickLook: return "quicklook"
            case .systemExtension: return "system extension"
            }
        }

        var service: UninstallServiceKind? {
            switch self {
            case .app, .loginItem: return .menuBarApp
            case .agent: return .loginAgent
            case .daemon: return .powerHelper
            case .developer, .spotlight, .quickLook, .systemExtension: return nil
            }
        }
    }
}

private extension BackgroundItemDump {
    static let appID = "ai.nightr.app"
    static let agentLabel = "ai.nightr.agent"
    static let appPath = "/applications/nightr.app"
    static let helperLabel = UninstallHelperProof.label

    private static func services(for fields: [Field: String], embedded: [String], role: Role) throws -> Set<UninstallServiceKind> {
        let all = Set(UninstallServiceKind.allCases)
        let attributed: Set<UninstallServiceKind> = role.service.map { [$0] } ?? all
        var matches: Set<UninstallServiceKind> = []
        let associated = try fields[.associatedBundleIDs].map { try list($0[...]) } ?? []
        let bundles = [fields[.bundleIdentifier]].compactMap { $0 }.filter { $0 != "(null)" } + associated
        guard bundles.allSatisfy(isIdentifierToken) else { throw InstallGuardError.systemFailure }

        // A helper can refer to its owning app without registering that app at
        // login. Use the containing record's role for those attributions.
        for identifier in bundles + [fields[.parentIdentifier]].compactMap({ $0 }) {
            guard let identity = serviceIdentifier(identifier) else { continue }
            matches.formUnion(identity.service == .menuBarApp ? attributed : [identity.service])
        }
        if let identifier = fields[.identifier], let identity = serviceIdentifier(identifier) {
            // For an agent or daemon, the app ID can be its attribution. An
            // explicit app role prefix is additional evidence about the app.
            if identity.service == .menuBarApp {
                matches.formUnion(attributed)
            } else {
                matches.insert(identity.service)
                if let service = role.service { matches.insert(service) }
            }
            if let prefix = identity.prefix { matches.insert(prefix) }
            if identity.hasUnknownServiceRole { matches.formUnion(all) }
        }
        // Embedded identifiers can declare items with no record of their own.
        for identifier in embedded {
            guard let identity = serviceIdentifier(identifier) else { continue }
            matches.insert(identity.prefix ?? identity.service)
            if identity.service != .menuBarApp { matches.insert(identity.service) }
            if identity.hasUnknownServiceRole { matches.formUnion(all) }
        }
        for field in [Field.url, .executablePath] {
            guard let value = fields[field], value != "(null)" else { continue }
            let path = try normalizedPath(value, isURL: field == .url)
            if path.hasSuffix("/library/launchagents/\(agentLabel).plist") {
                matches.insert(.loginAgent)
                if let service = role.service { matches.insert(service) }
            } else if path.hasSuffix("/library/launchdaemons/\(helperLabel).plist") ||
                        path == "/library/privilegedhelpertools/\(helperLabel)" ||
                        path == "/library/privilegedhelpertools/nightr-powerhelper" ||
                        path == "/contents/macos/nightr-powerhelper" ||
                        path == "\(appPath)/contents/macos/nightr-powerhelper" {
                matches.insert(.powerHelper)
                if let service = role.service { matches.insert(service) }
            } else if path == appPath || path.hasPrefix(appPath + "/") || path == "/contents/macos/nightrapp" {
                // The app and controller agent share the NightrApp executable.
                matches.formUnion(attributed)
            }
        }
        return matches
    }

    static func serviceIdentifier(_ value: String)
        -> (service: UninstallServiceKind, prefix: UninstallServiceKind?, hasUnknownServiceRole: Bool)? {
        var identifier = value[...]
        var prefix: UninstallServiceKind?
        var hasUnknownServiceRole = false
        if let dot = identifier.firstIndex(of: ".") {
            let code = identifier[..<dot]
            if !code.isEmpty, code.utf8.allSatisfy({ (48...57).contains($0) }), !InstallPolicy.validTeam(String(code)) {
                if let number = UInt32(code), String(number) == code {
                    prefix = Role(rawValue: UInt16(truncatingIfNeeded: number))?.service
                }
                hasUnknownServiceRole = prefix == nil
                identifier = identifier[identifier.index(after: dot)...]
            }
        }
        if let dot = identifier.firstIndex(of: "."), InstallPolicy.validTeam(String(identifier[..<dot])) {
            identifier = identifier[identifier.index(after: dot)...]
        }
        switch identifier {
        case appID: return (.menuBarApp, prefix, hasUnknownServiceRole)
        case agentLabel: return (.loginAgent, prefix, hasUnknownServiceRole)
        case helperLabel: return (.powerHelper, prefix, hasUnknownServiceRole)
        default: return nil
        }
    }

    // These are text aliases, not filesystem lookups. A record can remain in
    // the inventory after its bundle or executable was removed.
    static func normalizedPath(_ value: String, isURL: Bool) throws -> String {
        let path: String
        if value.lowercased().hasPrefix("file:") {
            path = try fileURLPath(value[...])
        } else if isURL, let delimiter = value.range(of: " -- file:") {
            let base = try fileURLPath(value[delimiter.lowerBound...].dropFirst(" -- ".count))
            let relative = try decodedPath(value[..<delimiter.lowerBound])
            path = base + "/" + relative
        } else if isURL {
            path = try decodedPath(value[...])
            guard path.hasPrefix("/") || path.hasPrefix("Contents/") || path.hasPrefix("./Contents/") else {
                throw InstallGuardError.systemFailure
            }
        } else {
            path = value.removingPercentEncoding ?? value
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

    static func fileURLPath(_ url: Substring) throws -> String {
        var path = url.dropFirst("file:".count)
        if path.hasPrefix("//") {
            let authorityAndPath = path.dropFirst(2)
            guard let slash = authorityAndPath.firstIndex(of: "/") else { throw InstallGuardError.systemFailure }
            let authority = authorityAndPath[..<slash].lowercased()
            guard authority.isEmpty || authority == "localhost" else { throw InstallGuardError.systemFailure }
            path = authorityAndPath[slash...]
        }
        guard path.hasPrefix("/"), !path.contains("?"), !path.contains("#") else {
            throw InstallGuardError.systemFailure
        }
        return try decodedPath(path)
    }

    static func decodedPath(_ value: Substring) throws -> String {
        guard let path = String(value).removingPercentEncoding else { throw InstallGuardError.systemFailure }
        return path
    }
}
