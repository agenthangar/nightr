import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One snapshot per probe. A standalone installation has no t state directory.
struct AgentCatalog: Sendable {
    static let bundled = AgentCatalog(names: [
        "claude", "codex", "cursor-agent", "opencode", "aider", "ori",
        "t-opencode", "t-aider", "t-ori"
    ])
    private let names: Set<String>
    private static let limit = 16_384

    static func load() -> AgentCatalog {
        let environment = ProcessInfo.processInfo.environment
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let state = environment["XDG_STATE_HOME"] ?? ""
        let root = state.hasPrefix("/") ? state : home + "/.local/state"
        return load(path: root + "/t/runtime/agents.tsv")
    }

    static func load(path: String) -> AgentCatalog {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return bundled }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              (info.st_mode & 0o777) == 0o600, info.st_size > 0, info.st_size <= off_t(limit) else {
            return bundled
        }
        var bytes = [UInt8](repeating: 0, count: limit + 1)
        let count = read(fd, &bytes, bytes.count)
        guard count == Int(info.st_size), let text = String(bytes: bytes.prefix(count), encoding: .utf8),
              text.hasSuffix("\n") else { return bundled }
        let rows = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        guard rows.first == "t-agents-v1", rows.count > 1 else { return bundled }
        var names = Set<String>()
        for row in rows.dropFirst() {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 2, fields.allSatisfy({
                $0.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z"#, options: .regularExpression) != nil
            }), names.insert(String(fields[0])).inserted else { return bundled }
        }
        return AgentCatalog(names: names)
    }

    func contains(_ executable: String) -> Bool {
        names.contains(executable)
    }
}
