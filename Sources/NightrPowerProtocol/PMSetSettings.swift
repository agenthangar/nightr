import Foundation
import CoreFoundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum PMSetSettings {
    /// Called after a successful pmset exit. A short pipe read is not EOF.
    /// Fail closed if another writer still owns the pipe, rather than blocking
    /// the helper's release timer or parsing just a prefix of the report.
    package static func completedOutput(from handle: FileHandle) throws -> String {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw PowerError.restoreFailed }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, data.count + count <= 16_384 else { throw PowerError.restoreFailed }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        if let output = String(data: data, encoding: .utf8) { return output }

        // pmset copies a UTF-8 process name into a fixed byte buffer with
        // strncat. Only an explicit setting in an otherwise complete report
        // can use this exception. Never infer an unset value from invalid UTF-8.
        guard data.last == 10 else { throw PowerError.restoreFailed }
        let rows = try data.split(separator: 10, omittingEmptySubsequences: false).map { row -> String in
            if let decoded = String(data: row, encoding: .utf8) { return decoded }
            guard let timer = timerWithClippedHolder(row) else { throw PowerError.restoreFailed }
            return timer
        }
        let output = rows.joined(separator: "\n")
        let lines = output.split(separator: "\n")
        guard isCompleteLiveReport(lines), (try? explicitSleepDisabled(in: lines)) != nil else {
            throw PowerError.restoreFailed
        }
        return output
    }

    private static func timerWithClippedHolder(_ row: Data) -> String? {
        let suffix = " (Graphics dim captured)"
        let graphics = row.suffix(suffix.utf8.count).elementsEqual(suffix.utf8) ? suffix : ""
        let timer = row.dropLast(graphics.utf8.count)
        guard let start = timer.lastIndex(where: { $0 & 0xc0 != 0x80 }) else { return nil }
        let fragment = timer[start...]
        let width: Int
        switch timer[start] {
        case 0xc2...0xdf: width = 2
        case 0xe0...0xef: width = 3
        case 0xf0...0xf4: width = 4
        default: return nil
        }
        guard fragment.count < width, let prefix = String(data: timer[..<start], encoding: .utf8) else { return nil }
        // Every allowed lead byte can start a scalar. If we also have the
        // second byte, validate its range (including overlongs and surrogates).
        if fragment.count > 1 {
            let completed = fragment + Data(repeating: 0x80, count: width - fragment.count)
            guard String(data: completed, encoding: .utf8) != nil else { return nil }
        }
        // Preserve the exact byte count. With no closing ')' the ordinary
        // timer parser accepts only the matching prefix and 254-byte limit.
        let repaired = prefix + String(repeating: "?", count: fragment.count) + graphics
        guard let key = liveSettingKey(in: repaired[...]), key == "sleep" || key == "displaysleep" else { return nil }
        return repaired
    }

    /// `pmset -g` exposes the global `disablesleep` mutation as `SleepDisabled`.
    /// Reject missing, malformed or duplicate observations rather than guessing.
    public static func sleepDisabled(in output: String) throws -> Int {
        guard let value = try explicitSleepDisabled(in: output.split(separator: "\n")) else {
            throw PowerError.externalChange
        }
        return value
    }

    /// An unset preference is usable only before taking ownership, and only
    /// when a successful root-domain snapshot corroborates the live report.
    public static func sleepDisabledForAcquisition(
        in output: String, readRootDomainProperties: () throws -> [String: Any]
    ) throws -> Int {
        let lines = output.split(separator: "\n")
        guard output.hasSuffix("\n"), isCompleteLiveReport(lines) else { throw PowerError.externalChange }
        if let value = try explicitSleepDisabled(in: lines) { return value }

        let properties = try readRootDomainProperties()
        guard !properties.isEmpty else { throw PowerError.externalChange }
        if let flag = properties["SleepDisabled"] {
            // The kernel publishes a Boolean. NSNumber's Bool conversion also
            // accepts numeric values, which are not evidence of this state.
            guard let flag = flag as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                  !flag.boolValue else { throw PowerError.externalChange }
        }
        return 0
    }

    private static func explicitSleepDisabled(in lines: [Substring]) throws -> Int? {
        var value: Int?
        for line in lines {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard let key = fields.first?.lowercased(),
                  key.hasPrefix("sleepdisabled") || key.hasPrefix("disablesleep") else { continue }
            guard value == nil, fields.count == 2, fields[0] == "SleepDisabled",
                  fields[1] == "0" || fields[1] == "1" else { throw PowerError.externalChange }
            value = fields[1] == "0" ? 0 : 1
        }
        return value
    }

    private static func isCompleteLiveReport(_ lines: [Substring]) -> Bool {
        guard let liveIndex = lines.firstIndex(of: "Currently in use:") else { return false }
        let system = lines[..<liveIndex]
        guard system.isEmpty || system.first == "System-wide power settings:" else { return false }
        var systemKeys: Set<Substring> = []
        for line in system.dropFirst() {
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard line.first == " " || line.first == "\t", fields.count == 2,
                  fields[0] == "SleepDisabled" || fields[0] == "DestroyFVKeyOnStandby" || fields[0] == "VACTDisabled",
                  fields[1] == "0" || fields[1] == "1",
                  systemKeys.insert(fields[0]).inserted else { return false }
        }

        var liveKeys: Set<String> = []
        for line in lines.dropFirst(liveIndex + 1) {
            guard let key = liveSettingKey(in: line), liveKeys.insert(key).inserted else { return false }
        }
        // The stock timers establish that pmset returned live settings;
        // the other rows depend on the Mac's supported features.
        return liveKeys.isSuperset(of: ["sleep", "displaysleep", "disksleep"])
    }

    private static func liveSettingKey(in line: Substring) -> String? {
        // pmset may leave the spaces in an unmapped setting's name.
        let label = #"\A[ \t]+[A-Za-z][A-Za-z0-9_-]*(?: [A-Za-z][A-Za-z0-9_-]*)*(?=[ \t]+[^ \t])"#
        guard let range = line.range(of: label, options: .regularExpression) else { return nil }
        let key = line[range].trimmingCharacters(in: .whitespaces).lowercased()
        guard key != "sleepdisabled", key != "disablesleep", key != "sleep disabled", key != "disable sleep" else { return nil }

        let rawValue = line[range.upperBound...]
        let pattern: String
        switch key {
        case "sleep", "displaysleep":
            return isValidTimerAndAnnotation(in: rawValue, key: key) ? key : nil
        case "disksleep": pattern = #"\A[0-9]+\z"#
        case "hibernatefile": pattern = #"\A/[^\p{Cc}]+\z"#
        default: pattern = #"\A-?[0-9]+\z"#
        }
        let value = rawValue.trimmingCharacters(in: .whitespaces)
        return value.range(of: pattern, options: .regularExpression) == nil ? nil : key
    }

    /// A pmset annotation buffer holds at most 254 UTF-8 bytes. A capped
    /// annotation can lack its closing parenthesis, including when its final
    /// buffered byte is a space; do not trim that byte before checking it.
    private static func isValidTimerAndAnnotation(in value: Substring, key: String) -> Bool {
        guard let timer = value.range(of: #"\A[ \t]+[0-9]+"#, options: .regularExpression) else { return false }
        var annotation = value[timer.upperBound...]
        if annotation.allSatisfy({ $0 == " " || $0 == "\t" }) { return true }
        // The graphics marker is printed separately, outside the buffer.
        if let graphics = annotation.range(of: #" \(Graphics dim captured\)[ \t]*\z"#, options: .regularExpression) {
            guard key == "displaysleep" else { return false }
            annotation = annotation[..<graphics.lowerBound]
            if annotation.isEmpty { return true }
        }

        let prefix = key == "sleep" ? " (sleep prevented by " : " (display sleep prevented by "
        guard annotation.hasPrefix(prefix),
              annotation.range(of: #"\p{Cc}"#, options: .regularExpression) == nil else { return false }
        return annotation.utf8.count == 254 || annotation.trimmingCharacters(in: .whitespaces).hasSuffix(")")
    }
}
