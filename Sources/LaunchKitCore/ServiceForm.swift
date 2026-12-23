import Foundation

/// The add/edit form of the app, as plain data: one field per control, text as the user typed it.
///
/// It exists so that the form is not a second definition of a service: a `Service` is turned into
/// a form (`init(service:)`), edited, validated and turned back (`build()`). Whatever the form has
/// no control for stays in `extraYAML` untouched, so editing a hand-written service loses nothing.
/// The rules live here, not in the view, to be testable without a window.
public struct ServiceForm: Equatable {
    /// The first decision of the form, because it changes what the other fields mean.
    public enum Kind: String, CaseIterable {
        /// Started by a trigger (login, boot, volume mount, interval), does its work and exits.
        case job
        /// Meant to run all the time: launchd starts it and restarts it according to `restart`.
        case server
    }

    public enum Restart: String, CaseIterable {
        case always, onFailure, onCrash
        /// A `KeepAlive` mapping the form has no control for; it is kept in `extraYAML`.
        case custom
    }

    public var kind = Kind.job
    public var domain = Domain.user
    public var enabled = true
    public var label = ""
    public var description = ""

    /// Program which runs the script (`/bin/bash`, a path of node...). Empty = the file is executed directly.
    public var interpreter = "/bin/bash"
    public var script = ""
    /// One argument per line.
    public var arguments = ""
    public var workingDirectory = ""
    /// One `NAME=value` per line.
    public var environment = ""

    // job
    public var runAtLoad = true
    public var startOnMount = false
    public var startInterval = ""

    // server
    public var restart = Restart.always
    public var throttle = ""
    public var healthEnabled = false
    public var healthCommand = ""
    public var healthInterval = "30"
    public var healthRetries = "3"

    public var stdoutPath = ""
    public var stderrPath = ""
    public var openCommand = ""
    /// Other launchd keys, as YAML.
    public var extraYAML = ""

    public init() {}

    /// Keys the form writes itself; they are refused in `extraYAML`.
    static let managed: Set<String> = [
        "Label", "Program", "ProgramArguments", "WorkingDirectory", "EnvironmentVariables",
        "RunAtLoad", "StandardOutPath", "StandardErrorPath",
    ]
    static let managedJob: Set<String> = ["StartOnMount", "StartInterval"]
    static let managedServer: Set<String> = ["KeepAlive", "ThrottleInterval"]

    // MARK: service -> form

    public init(service s: Service) {
        var rest = s.plist
        func take(_ key: String, where ok: (Value) -> Bool = { _ in true }) -> Value? {
            guard let i = rest.firstIndex(where: { $0.key == key }), ok(rest[i].value) else { return nil }
            return rest.remove(at: i).value
        }
        func isString(_ v: Value) -> Bool { v.stringValue != nil }
        func isInt(_ v: Value) -> Bool { if case .int = v { return true }; return false }
        func isBool(_ v: Value) -> Bool { if case .bool = v { return true }; return false }

        domain = s.domain
        enabled = s.enabled
        description = s.description ?? ""
        openCommand = s.openCommand ?? ""
        label = take("Label", where: isString)?.stringValue ?? ""

        var args = take("ProgramArguments", where: { $0.stringArray != nil })?.stringArray ?? []
        if args.isEmpty, let p = take("Program", where: isString)?.stringValue { args = [p] }
        if let first = args.first, Inspector.interpreters.contains((first as NSString).lastPathComponent), args.count > 1 {
            interpreter = first
            args.removeFirst()
            // `/bin/sh -c "..."`: there is no script file, everything after the interpreter is arguments
            if let next = args.first, !next.hasPrefix("-") {
                script = next
                args.removeFirst()
            }
        } else {
            interpreter = ""
            if !args.isEmpty { script = args.removeFirst() }
        }
        arguments = args.joined(separator: "\n")

        workingDirectory = take("WorkingDirectory", where: isString)?.stringValue ?? ""
        if case .dict(let pairs)? = take("EnvironmentVariables", where: {
            if case .dict(let p) = $0 { return p.allSatisfy { $0.value.stringValue != nil } }
            return false
        }) {
            environment = pairs.map { "\($0.key)=\($0.value.stringValue ?? "")" }.joined(separator: "\n")
        }

        kind = s.isLongRunning ? .server : .job
        if case .bool(let b)? = take("RunAtLoad", where: isBool) { runAtLoad = b } else { runAtLoad = false }
        switch kind {
        case .job:
            if case .bool(let b)? = take("StartOnMount", where: isBool) { startOnMount = b }
            if case .int(let n)? = take("StartInterval", where: isInt) { startInterval = String(n) }
        case .server:
            switch s["KeepAlive"] {
            case .bool(true)?: restart = .always
            case .dict(let p)? where p == [Value.Pair("SuccessfulExit", .bool(false))]: restart = .onFailure
            case .dict(let p)? where p == [Value.Pair("Crashed", .bool(true))]: restart = .onCrash
            default: restart = .custom
            }
            if restart != .custom { _ = take("KeepAlive") }
            if case .int(let n)? = take("ThrottleInterval", where: isInt) { throttle = String(n) }
        }

        if let h = s.healthcheck {
            healthEnabled = true
            healthCommand = h.command
            healthInterval = String(h.interval)
            healthRetries = String(h.retries)
        }

        stdoutPath = take("StandardOutPath", where: isString)?.stringValue ?? ""
        stderrPath = take("StandardErrorPath", where: isString)?.stringValue ?? ""
        extraYAML = rest.isEmpty ? "" : ((try? Config.yaml(pairs: rest)) ?? "")
    }

    // MARK: form -> service

    func lines(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var programArguments: [String] {
        var out: [String] = []
        if !trimmed(interpreter).isEmpty { out.append(trimmed(interpreter)) }
        if !trimmed(script).isEmpty { out.append(trimmed(script)) }
        return out + lines(arguments)
    }

    func extraPairs() throws -> [Value.Pair] {
        trimmed(extraYAML).isEmpty ? [] : try Config.parsePairs(yaml: extraYAML)
    }

    /// Throws only when `extraYAML` is not valid YAML; everything else is reported by `validate`.
    public func build() throws -> Service {
        var plist: [Value.Pair] = [.init("Label", .string(trimmed(label)))]
        plist.append(.init("ProgramArguments", .array(programArguments.map { .string($0) })))
        if !trimmed(workingDirectory).isEmpty { plist.append(.init("WorkingDirectory", .string(trimmed(workingDirectory)))) }
        let env = lines(environment).compactMap { line -> Value.Pair? in
            guard let eq = line.firstIndex(of: "="), eq != line.startIndex else { return nil }
            return .init(String(line[..<eq]).trimmingCharacters(in: .whitespaces), .string(String(line[line.index(after: eq)...])))
        }
        if !env.isEmpty { plist.append(.init("EnvironmentVariables", .dict(env))) }

        switch kind {
        case .job:
            if runAtLoad { plist.append(.init("RunAtLoad", .bool(true))) }
            if startOnMount { plist.append(.init("StartOnMount", .bool(true))) }
            if let n = Int(trimmed(startInterval)) { plist.append(.init("StartInterval", .int(n))) }
        case .server:
            // a server which is not started when it is loaded would wait for somebody to start it by hand
            plist.append(.init("RunAtLoad", .bool(true)))
            switch restart {
            case .always: plist.append(.init("KeepAlive", .bool(true)))
            case .onFailure: plist.append(.init("KeepAlive", .dict([.init("SuccessfulExit", .bool(false))])))
            case .onCrash: plist.append(.init("KeepAlive", .dict([.init("Crashed", .bool(true))])))
            case .custom: break
            }
            if let n = Int(trimmed(throttle)) { plist.append(.init("ThrottleInterval", .int(n))) }
        }
        if !trimmed(stdoutPath).isEmpty { plist.append(.init("StandardOutPath", .string(trimmed(stdoutPath)))) }
        if !trimmed(stderrPath).isEmpty { plist.append(.init("StandardErrorPath", .string(trimmed(stderrPath)))) }
        plist += try extraPairs()

        var health: Healthcheck?
        if kind == .server && healthEnabled {
            health = Healthcheck(command: trimmed(healthCommand), interval: Int(trimmed(healthInterval)) ?? 0, retries: Int(trimmed(healthRetries)) ?? 0)
        }
        return Service(domain: domain, enabled: enabled, description: trimmed(description).isEmpty ? nil : trimmed(description),
                       plist: plist, openCommand: trimmed(openCommand).isEmpty ? nil : openCommand, healthcheck: health)
    }

    // MARK: validation

    public struct Problems: Equatable {
        /// Field name -> what is wrong. Saving is blocked while there is any.
        public var errors: [String: String] = [:]
        /// Worth knowing, not blocking.
        public var warnings: [String] = []
        public var isValid: Bool { errors.isEmpty }

        mutating func error(_ field: String, _ message: String) {
            if errors[field] == nil { errors[field] = message }
        }
    }

    /// `otherLabels`: Labels of all other services, to refuse a duplicate.
    public func validate(env: Env, otherLabels: Set<String>) -> Problems {
        var p = Problems()
        let fm = FileManager.default
        func expand(_ s: String) -> String { Value.expandTilde(trimmed(s), home: env.home) }
        func absolute(_ s: String) -> Bool { expand(s).hasPrefix("/") }

        // label
        let l = trimmed(label)
        if l.isEmpty {
            p.error("label", "Required. A unique name, usually reverse-DNS: com.you.what-it-does")
        } else if l.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) == nil {
            p.error("label", "Only letters, digits, dot, dash and underscore")
        } else if otherLabels.contains(l) {
            p.error("label", "Another service already has this Label")
        }

        // program
        let interp = trimmed(interpreter), file = trimmed(script)
        if !interp.isEmpty {
            if !absolute(interp) { p.error("interpreter", "Must be an absolute path: launchd has no PATH of your shell") }
            else if !fm.isExecutableFile(atPath: expand(interp)) { p.error("interpreter", "Does not exist or is not executable") }
            else if expand(interp).contains("/.asdf/shims/") { p.warnings.append("Run with: an asdf shim depends on your shell setup, use the real binary (asdf which node)") }
        }
        if file.isEmpty {
            if interp.isEmpty || lines(arguments).isEmpty { p.error("script", "Required: the script or program to run") }
        } else if !absolute(file) {
            p.error("script", "Must be an absolute path (or start with ~/)")
        } else if !fm.fileExists(atPath: expand(file)) {
            p.error("script", "File does not exist")
        } else if interp.isEmpty && !fm.isExecutableFile(atPath: expand(file)) {
            p.error("script", "Not executable: choose what to run it with, or chmod +x it")
        } else if domain == .user {
            let protected = ["Documents", "Desktop", "Downloads"].map { env.home + "/" + $0 + "/" }
            if protected.contains(where: { expand(file).hasPrefix($0) }) {
                p.warnings.append("Script is in a folder protected by macOS privacy: launchd jobs can be blocked there without a prompt")
            }
        }

        let wd = trimmed(workingDirectory)
        if !wd.isEmpty {
            var isDir: ObjCBool = false
            if !absolute(wd) { p.error("workingDirectory", "Must be an absolute path (or start with ~/)") }
            else if !fm.fileExists(atPath: expand(wd), isDirectory: &isDir) || !isDir.boolValue { p.error("workingDirectory", "Directory does not exist") }
        }
        for line in lines(environment) {
            guard let eq = line.firstIndex(of: "="), eq != line.startIndex else {
                p.error("environment", line.hasPrefix("=") ? "A variable has a value but no name" : "Each line must be NAME=value, got: \(line)")
                break
            }
            let name = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) == nil {
                p.error("environment", "`\(name)` is not a valid variable name (letters, digits, underscore)")
                break
            }
        }
        let names = ServiceForm.environmentRows(environment).map(\.name)
        if let dup = names.first(where: { n in names.filter { $0 == n }.count > 1 }) {
            p.error("environment", "`\(dup)` is set more than once")
        }

        func number(_ text: String, _ field: String, min: Int, required: Bool = false) {
            let t = trimmed(text)
            if t.isEmpty {
                if required { p.error(field, "Required, a number") }
            } else if let n = Int(t) {
                if n < min { p.error(field, "Must be at least \(min)") }
            } else {
                p.error(field, "Must be a whole number")
            }
        }

        var extra: [Value.Pair] = []
        do { extra = try extraPairs() } catch { p.error("extraYAML", "\(error)") }
        var taken = ServiceForm.managed
        taken.formUnion(kind == .job ? ServiceForm.managedJob : (restart == .custom ? ["ThrottleInterval"] : ServiceForm.managedServer))
        for pair in extra {
            if let first = pair.key.unicodeScalars.first, !CharacterSet.uppercaseLetters.contains(first) {
                p.error("extraYAML", "`\(pair.key)`: only launchd keys (PascalCase) belong here")
            } else if taken.contains(pair.key) {
                p.error("extraYAML", "`\(pair.key)` is set by the form above, remove it here")
            }
        }

        switch kind {
        case .job:
            number(startInterval, "startInterval", min: 1)
            let triggers: Set<String> = ["StartCalendarInterval", "WatchPaths", "QueueDirectories", "KeepAlive"]
            if !runAtLoad && !startOnMount && trimmed(startInterval).isEmpty && !extra.contains(where: { triggers.contains($0.key) }) {
                p.error("triggers", "Pick at least one: without a trigger it would never run")
            }
        case .server:
            number(throttle, "throttle", min: 1)
            if restart == .custom && !extra.contains(where: { $0.key == "KeepAlive" }) {
                p.error("restart", "Custom policy needs a KeepAlive mapping in the other launchd keys")
            }
            if healthEnabled {
                if trimmed(healthCommand).isEmpty { p.error("healthCommand", "Required: a command which exits 0 when the server is healthy") }
                number(healthInterval, "healthInterval", min: 5, required: true)
                number(healthRetries, "healthRetries", min: 1, required: true)
            } else {
                p.warnings.append("No health check: launchd restarts the server only when its process exits, not when it hangs")
            }
        }

        // logs
        for (field, path) in [("stdoutPath", stdoutPath), ("stderrPath", stderrPath)] where !trimmed(path).isEmpty {
            var isDir: ObjCBool = false
            let dir = (expand(path) as NSString).deletingLastPathComponent
            if !absolute(path) { p.error(field, "Must be an absolute path (or start with ~/)") }
            else if fm.fileExists(atPath: expand(path), isDirectory: &isDir) && isDir.boolValue { p.error(field, "This is a directory, give a file") }
            else if !fm.fileExists(atPath: dir, isDirectory: &isDir) || !isDir.boolValue { p.error(field, "Directory \(dir) does not exist, launchd will not create it") }
        }
        if trimmed(stdoutPath).isEmpty && trimmed(stderrPath).isEmpty {
            p.warnings.append("No log files: launchd discards the output, there will be nothing to look at when it fails")
        }
        if domain == .system {
            p.warnings.append("System domain: runs as root at boot, saving asks for an administrator password. The script must be owned by root, and there is no Keychain, ssh-agent or GUI")
        }

        // anything the model itself refuses and the form did not catch
        if p.errors.isEmpty, let s = try? build() {
            for issue in s.validate() where issue.level == .fail { p.error("general", issue.message) }
        }
        return p
    }

    // MARK: helpers for the view

    /// `~/Library/Logs/<label>.log`, the conventional place.
    public var suggestedLogPath: String {
        "~/Library/Logs/" + (trimmed(label).isEmpty ? "my-service" : trimmed(label)) + ".log"
    }

    /// What usually runs a file with this extension. nil = leave the current choice.
    public static func interpreter(forFile path: String, nodePaths: [String]) -> String? {
        switch (path as NSString).pathExtension.lowercased() {
        case "sh", "bash": return "/bin/bash"
        case "zsh": return "/bin/zsh"
        case "js", "mjs", "cjs", "ts": return nodePaths.first
        case "py": return "/usr/bin/python3"
        case "scpt", "applescript": return "/usr/bin/osascript"
        default: return FileManager.default.isExecutableFile(atPath: path) ? "" : nil
        }
    }

    /// The PATH of the user's own interactive login shell (with asdf, homebrew, nvm... as set up in
    /// .zshrc / .zprofile), for a job which needs the same tools as the terminal. launchd gives a
    /// job only /usr/bin:/bin:/usr/sbin:/sbin and reads none of those files.
    /// Runs the shell once; nil when it gives nothing usable.
    public static func shellPath() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        // markers: an interactive shell may print a banner or a prompt around the value
        let r = Shell.run(shell, ["-ilc", "printf '<<LK<%s>LK>>' \"$PATH\""])
        guard let a = r.out.range(of: "<<LK<"), let b = r.out.range(of: ">LK>>", range: a.upperBound..<r.out.endIndex) else { return nil }
        let path = String(r.out[a.upperBound..<b.lowerBound])
        return path.contains("/") ? path : nil
    }

    /// `NAME=value` lines <-> rows, for the editor with one row per variable.
    public static func environmentRows(_ text: String) -> [(name: String, value: String)] {
        text.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { line in
            guard let eq = line.firstIndex(of: "=") else { return (line.trimmingCharacters(in: .whitespaces), "") }
            return (String(line[..<eq]).trimmingCharacters(in: .whitespaces), String(line[line.index(after: eq)...]))
        }
    }

    /// Rows which are completely empty are left out; a row with only a value is kept, so that
    /// validation can point at the missing name.
    public static func environmentText(_ rows: [(name: String, value: String)]) -> String {
        rows.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty || !$0.value.isEmpty }
            .map { "\($0.name.trimmingCharacters(in: .whitespaces))=\($0.value)" }.joined(separator: "\n")
    }

    /// Real node binaries on this machine (never version-manager shims), newest first.
    public static func findNode(home: String) -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        for root in [home + "/.asdf/installs/nodejs", home + "/.nvm/versions/node"] {
            let versions = ((try? fm.contentsOfDirectory(atPath: root)) ?? [])
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            found += versions.map { root + "/" + $0 + "/bin/node" }
        }
        found += ["/opt/homebrew/bin/node", "/usr/local/bin/node"]
        return found.filter { fm.isExecutableFile(atPath: $0) }
    }
}
