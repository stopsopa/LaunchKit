import Foundation
import Yams

public enum Domain: String, CaseIterable {
    case user
    case system
}

public struct ConfigError: Error, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public enum Level: Int, Comparable {
    case ok = 0, info, warn, fail
    public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
}

public struct Issue: Equatable {
    public let level: Level
    public let message: String
    public init(_ level: Level, _ message: String) {
        self.level = level
        self.message = message
    }
}

/// launchd only notices a process that exits. This catches one that is alive but not answering.
public struct Healthcheck: Equatable {
    /// Shell command; exit 0 = healthy.
    public var command: String
    /// Seconds between checks.
    public var interval: Int
    /// Consecutive failures (5 s apart) before the service is restarted.
    public var retries: Int

    public init(command: String, interval: Int = 30, retries: Int = 3) {
        self.command = command
        self.interval = interval
        self.retries = retries
    }
}

/// One entry of `services:`. PascalCase keys are launchd plist keys (kept verbatim in `plist`),
/// lowercase keys belong to LaunchKit.
public struct Service: Equatable {
    public var domain: Domain
    public var enabled: Bool
    public var description: String?
    /// Shell command used by "Open" for this service's files; overrides the top-level one.
    public var openCommand: String?
    public var healthcheck: Healthcheck?
    /// Set on the companion job generated from another service's `healthcheck:`; never written to config.
    public var derivedFrom: String?
    public var plist: [Value.Pair]

    public init(domain: Domain = .user, enabled: Bool = true, description: String? = nil, plist: [Value.Pair],
                openCommand: String? = nil, healthcheck: Healthcheck? = nil, derivedFrom: String? = nil) {
        self.domain = domain
        self.enabled = enabled
        self.description = description
        self.plist = plist
        self.openCommand = openCommand
        self.healthcheck = healthcheck
        self.derivedFrom = derivedFrom
    }

    public static let healthcheckSuffix = ".healthcheck"

    /// The launchd job that implements `healthcheck:`: runs the command every `interval` seconds and
    /// restarts the service (`launchctl kickstart -k`) after `retries` consecutive failures.
    public func healthcheckService(target: String) -> Service? {
        guard let h = healthcheck, derivedFrom == nil else { return nil }
        let script = """
        /bin/launchctl print \(target) >/dev/null 2>&1 || exit 0
        i=0
        while [ $i -lt \(h.retries) ]; do
          if ( \(h.command) ) >/dev/null 2>&1; then exit 0; fi
          i=$((i+1))
          if [ $i -lt \(h.retries) ]; then sleep 5; fi
        done
        echo "$(date '+%Y-%m-%d %H:%M:%S') healthcheck failed \(h.retries)x, restarting \(label)"
        /bin/launchctl kickstart -k \(target)
        exit 1
        """
        var plist: [Value.Pair] = [
            .init("Label", .string(label + Service.healthcheckSuffix)),
            .init("ProgramArguments", .array([.string("/bin/sh"), .string("-c"), .string(script)])),
            .init("StartInterval", .int(h.interval)),
        ]
        // Restart events go to the service's own log, where you would look for them.
        if let log = self["StandardErrorPath"] ?? self["StandardOutPath"] {
            plist.append(.init("StandardOutPath", log))
            plist.append(.init("StandardErrorPath", log))
        }
        return Service(domain: domain, enabled: enabled,
                       description: "Health check for \(label), generated from its `healthcheck:` key. Last exit code 0 = healthy.",
                       plist: plist, openCommand: openCommand, derivedFrom: label)
    }

    /// launchd keeps it alive (a server), as opposed to a job that runs once per trigger.
    public var isLongRunning: Bool {
        switch self["KeepAlive"] {
        case .bool(let b)?: return b
        case .dict?: return true
        default: return false
        }
    }

    /// The restart policy in words. It is launchd's KeepAlive, nothing LaunchKit adds.
    /// What it is, in two words, for lists.
    public var kindTitle: String {
        if derivedFrom != nil { return "health check" }
        return isLongRunning ? "server" : "script"
    }

    public var restartPolicy: String {
        let throttle: String
        if case .int(let t)? = self["ThrottleInterval"] { throttle = "\(t) s" } else { throttle = "10 s (default ThrottleInterval)" }
        switch self["KeepAlive"] {
        case .bool(true)?:
            return "always restarted when it exits, at most once per \(throttle)"
        case .dict(let pairs)?:
            let conds = pairs.map { p -> String in
                switch (p.key, p.value) {
                case ("SuccessfulExit", .bool(false)): return "it exits with an error (not after a clean exit 0)"
                case ("SuccessfulExit", .bool(true)): return "it exits cleanly"
                case ("Crashed", .bool(true)): return "it crashes (killed by a signal)"
                default: return "\(p.key) condition holds"
                }
            }
            return "restarted when " + conds.joined(separator: " and ") + ", at most once per \(throttle)"
        default:
            if case .int(let n)? = self["StartInterval"] { return "runs every \(n) s" }
            return "never restarted: runs once per trigger (add KeepAlive for a server)"
        }
    }

    public subscript(key: String) -> Value? {
        plist.first { $0.key == key }?.value
    }

    public var label: String { self["Label"]?.stringValue ?? "" }

    /// The plist content with `~` expanded, as launchd will see it.
    public func expandedPlist(home: String) -> [String: Any] {
        Value.dict(plist).expandingTilde(home: home).plistObject as? [String: Any] ?? [:]
    }

    public func expanded(_ key: String, home: String) -> Value? {
        self[key]?.expandingTilde(home: home)
    }

    // MARK: validation

    private enum Kind { case string, int, bool, strings, stringMap, boolOrDict, dictOrArray, stringOrStrings }

    private static let known: [String: Kind] = [
        "Label": .string, "Program": .string, "ProgramArguments": .strings,
        "RunAtLoad": .bool, "StartOnMount": .bool, "StartInterval": .int,
        "StartCalendarInterval": .dictOrArray, "KeepAlive": .boolOrDict,
        "WatchPaths": .strings, "QueueDirectories": .strings,
        "WorkingDirectory": .string, "RootDirectory": .string,
        "EnvironmentVariables": .stringMap,
        "StandardOutPath": .string, "StandardErrorPath": .string, "StandardInPath": .string,
        "UserName": .string, "GroupName": .string, "ProcessType": .string,
        "ThrottleInterval": .int, "ExitTimeOut": .int, "Nice": .int, "Umask": .int,
        "AbandonProcessGroup": .bool, "LowPriorityIO": .bool, "Disabled": .bool,
        "LimitLoadToSessionType": .stringOrStrings,
    ]

    public func validate() -> [Issue] {
        var issues: [Issue] = []
        let label = self.label
        if self["Label"] == nil {
            issues.append(Issue(.fail, "Label is required"))
        } else if label.isEmpty || label.contains("/") || label.contains(" ") {
            issues.append(Issue(.fail, "Label must be a non-empty string without spaces or slashes"))
        }
        if self["Program"] == nil && self["ProgramArguments"] == nil {
            issues.append(Issue(.fail, "Program or ProgramArguments is required"))
        }
        if let args = self["ProgramArguments"]?.stringArray, args.isEmpty {
            issues.append(Issue(.fail, "ProgramArguments must not be empty"))
        }
        for pair in plist {
            guard let kind = Service.known[pair.key] else {
                issues.append(Issue(.info, "\(pair.key): not a key LaunchKit validates, passed to launchd as is"))
                continue
            }
            let v = pair.value
            let ok: Bool
            let want: String
            switch kind {
            case .string: want = "a string"; if case .string = v { ok = true } else { ok = false }
            case .int: want = "an integer"; if case .int = v { ok = true } else { ok = false }
            case .bool: want = "true or false"; if case .bool = v { ok = true } else { ok = false }
            case .strings: want = "a list of strings"; ok = v.stringArray != nil
            case .stringMap:
                want = "a mapping of strings"
                if case .dict(let pairs) = v { ok = pairs.allSatisfy { $0.value.stringValue != nil } } else { ok = false }
            case .boolOrDict:
                want = "true/false or a mapping"
                switch v { case .bool, .dict: ok = true; default: ok = false }
            case .dictOrArray:
                want = "a mapping or a list of mappings"
                switch v { case .dict, .array: ok = true; default: ok = false }
            case .stringOrStrings:
                want = "a string or a list of strings"
                ok = v.stringValue != nil || v.stringArray != nil
            }
            if !ok { issues.append(Issue(.fail, "\(pair.key) must be \(want), got \(v.typeName)")) }
        }
        if self["Disabled"] != nil {
            issues.append(Issue(.warn, "Disabled: use the lowercase `enabled:` key instead, launchd's override database ignores this"))
        }
        if let h = healthcheck {
            if h.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { issues.append(Issue(.fail, "healthcheck.command must not be empty")) }
            if h.interval < 5 { issues.append(Issue(.fail, "healthcheck.interval must be at least 5 seconds")) }
            if h.retries < 1 { issues.append(Issue(.fail, "healthcheck.retries must be at least 1")) }
        }
        if domain == .user && self["UserName"] != nil {
            issues.append(Issue(.warn, "UserName is ignored for domain: user"))
        }
        return issues
    }
}

public struct Config: Equatable {
    public var version: Int
    /// Default "Open" command for every service. Receives $ABSOLUTE_PATH_TO_FILE, $LINE, $COLUMN, $LABEL.
    public var openCommand: String?
    public var services: [Service]

    public init(version: Int = 1, services: [Service] = [], openCommand: String? = nil) {
        self.version = version
        self.services = services
        self.openCommand = openCommand
    }

    /// Config plus the companion jobs generated from `healthcheck:`. Idempotent. This is what gets
    /// inspected and synced; `save`/`yaml` always write only the services you defined.
    public func resolved(_ env: Env) -> Config {
        var out = self
        out.services = []
        for s in services where s.derivedFrom == nil {
            out.services.append(s)
            if let h = s.healthcheckService(target: env.serviceTarget(s.domain, s.label)) { out.services.append(h) }
        }
        return out
    }

    public func openCommand(for service: Service) -> String? {
        service.openCommand ?? openCommand
    }

    public func service(_ label: String) -> Service? {
        services.first { $0.label == label }
    }

    /// Config-wide problems (per-service ones come from `Service.validate`).
    public func validate() -> [Issue] {
        var issues: [Issue] = []
        var seen = Set<String>()
        for s in services where !s.label.isEmpty {
            if !seen.insert(s.label).inserted {
                issues.append(Issue(.fail, "Label \(s.label) is used by more than one service"))
            }
        }
        return issues
    }

    // MARK: load

    public static func load(path: String) throws -> Config {
        guard let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) else {
            throw ConfigError("cannot read \(path)")
        }
        return try parse(text)
    }

    public static func parse(_ yaml: String) throws -> Config {
        let node: Node?
        do { node = try Yams.compose(yaml: yaml) } catch { throw ConfigError("invalid YAML: \(error)") }
        guard let root = node else { return Config() }
        guard case .dict(let top) = try value(from: root) else { throw ConfigError("top level must be a mapping") }
        var config = Config()
        for pair in top {
            switch pair.key {
            case "version":
                guard case .int(let v) = pair.value else { throw ConfigError("version must be an integer") }
                guard v == 1 else { throw ConfigError("unsupported config version \(v)") }
                config.version = v
            case "open_command":
                guard let s = pair.value.stringValue else { throw ConfigError("open_command must be a string") }
                config.openCommand = s
            case "services":
                guard case .array(let items) = pair.value else { throw ConfigError("services must be a list") }
                config.services = try items.enumerated().map { try parseService($0.element, index: $0.offset) }
            default:
                throw ConfigError("unknown top-level key `\(pair.key)`")
            }
        }
        return config
    }

    public static func parseService(yaml: String) throws -> Service {
        let node: Node?
        do { node = try Yams.compose(yaml: yaml) } catch { throw ConfigError("invalid YAML: \(error)") }
        guard let root = node else { throw ConfigError("empty service") }
        return try parseService(try value(from: root), index: nil)
    }

    /// A YAML mapping as ordered pairs: the "other launchd keys" box of the form.
    public static func parsePairs(yaml: String) throws -> [Value.Pair] {
        let node: Node?
        do { node = try Yams.compose(yaml: yaml) } catch { throw ConfigError("invalid YAML: \(error)") }
        guard let root = node else { return [] }
        guard case .dict(let pairs) = try value(from: root) else { throw ConfigError("must be a mapping of launchd keys, e.g. `Nice: 5`") }
        return pairs
    }

    public static func yaml(pairs: [Value.Pair]) throws -> String {
        try Yams.serialize(node: node(for: .dict(pairs)), indent: 2, width: -1, allowUnicode: true)
    }

    private static func parseService(_ v: Value, index: Int?) throws -> Service {
        let at = index.map { "services[\($0)]" } ?? "service"
        guard case .dict(let pairs) = v else { throw ConfigError("\(at) must be a mapping") }
        var service = Service(plist: [])
        for pair in pairs {
            if let first = pair.key.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first) {
                service.plist.append(pair)
                continue
            }
            switch pair.key {
            case "domain":
                guard let s = pair.value.stringValue, let d = Domain(rawValue: s) else {
                    throw ConfigError("\(at): domain must be `user` or `system`")
                }
                service.domain = d
            case "enabled":
                guard case .bool(let b) = pair.value else { throw ConfigError("\(at): enabled must be true or false") }
                service.enabled = b
            case "description":
                guard let s = pair.value.stringValue else { throw ConfigError("\(at): description must be a string") }
                service.description = s
            case "open_command":
                guard let s = pair.value.stringValue else { throw ConfigError("\(at): open_command must be a string") }
                service.openCommand = s
            case "healthcheck":
                guard case .dict(let fields) = pair.value else { throw ConfigError("\(at): healthcheck must be a mapping with `command`") }
                var h = Healthcheck(command: "")
                for f in fields {
                    switch (f.key, f.value) {
                    case ("command", .string(let c)): h.command = c
                    case ("interval", .int(let n)): h.interval = n
                    case ("retries", .int(let n)): h.retries = n
                    default: throw ConfigError("\(at): healthcheck.\(f.key) is unknown or has the wrong type (command: string, interval: seconds, retries: count)")
                    }
                }
                service.healthcheck = h
            default:
                throw ConfigError("\(at): unknown key `\(pair.key)` (launchd keys are PascalCase; LaunchKit keys are domain, enabled, description, open_command, healthcheck)")
            }
        }
        return service
    }

    private static func value(from node: Node) throws -> Value {
        switch node {
        case .scalar(let scalar):
            let s = scalar.string
            guard scalar.style == .plain || scalar.style == .any else { return .string(s) }
            return resolvePlain(s)
        case .sequence(let seq):
            return .array(try seq.map { try value(from: $0) })
        case .mapping(let map):
            var pairs: [Value.Pair] = []
            for (k, v) in map {
                guard let key = k.string else { throw ConfigError("mapping keys must be strings") }
                if pairs.contains(where: { $0.key == key }) { throw ConfigError("duplicate key `\(key)`") }
                pairs.append(Value.Pair(key, try value(from: v)))
            }
            return .dict(pairs)
        case .alias:
            throw ConfigError("YAML aliases are not supported")
        }
    }

    /// How an unquoted YAML scalar is typed. Deliberately small: true/false, integers, decimals.
    static func resolvePlain(_ s: String) -> Value {
        switch s.lowercased() {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: break
        }
        if let i = Int(s) { return .int(i) }
        if s.contains("."), s.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }), let d = Double(s) { return .double(d) }
        return .string(s)
    }

    // MARK: save

    public func yaml() throws -> String {
        var top: [(Node, Node)] = [(Node("version"), Node(String(version)))]
        if let c = openCommand { top.append((Node("open_command"), Config.node(for: .string(c)))) }
        top.append((Node("services"), Node(services.filter { $0.derivedFrom == nil }.map { Config.node(for: $0) }, Tag(.seq), .block)))
        return try Yams.serialize(node: Node(top, Tag(.map), .block), indent: 2, width: -1, allowUnicode: true)
    }

    public static func yaml(for service: Service) throws -> String {
        try Yams.serialize(node: node(for: service), indent: 2, width: -1, allowUnicode: true)
    }

    private static func node(for s: Service) -> Node {
        var pairs: [(Node, Node)] = [
            (Node("domain"), Node(s.domain.rawValue)),
            (Node("enabled"), Node(s.enabled ? "true" : "false")),
        ]
        if let d = s.description { pairs.append((Node("description"), node(for: .string(d)))) }
        if let c = s.openCommand { pairs.append((Node("open_command"), node(for: .string(c)))) }
        if let h = s.healthcheck {
            pairs.append((Node("healthcheck"), node(for: .dict([
                .init("command", .string(h.command)), .init("interval", .int(h.interval)), .init("retries", .int(h.retries)),
            ]))))
        }
        for p in s.plist { pairs.append((Node(p.key), node(for: p.value))) }
        return Node(pairs, Tag(.map), .block)
    }

    private static func node(for v: Value) -> Node {
        switch v {
        case .bool(let b): return Node(b ? "true" : "false")
        case .int(let i): return Node(String(i))
        case .double(let d): return Node(String(d))
        case .string(let s):
            if s.contains("\n") { return Node(s, Tag(.str), .literal) }
            let ambiguous = s.isEmpty || s == "~" || s.lowercased() == "null" || resolvePlain(s) != .string(s)
            return Node(s, Tag(.str), ambiguous ? .doubleQuoted : .any)
        case .array(let items): return Node(items.map { node(for: $0) }, Tag(.seq), .block)
        case .dict(let pairs): return Node(pairs.map { (Node($0.key), node(for: $0.value)) }, Tag(.map), .block)
        }
    }

    /// Writes the config, keeping the previous file as `config.yaml.bak` (YAML comments do not survive a rewrite).
    public func save(path: String) throws {
        let fm = FileManager.default
        let text = try yaml()
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: path) {
            let bak = path + ".bak"
            try? fm.removeItem(atPath: bak)
            try fm.copyItem(atPath: path, toPath: bak)
        }
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
