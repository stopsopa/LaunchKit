import Foundation

public struct RunResult {
    public var exitCode: Int?
    public var timedOut: Bool
    public var runs: Int?
}

public struct Ops {
    public let env: Env
    public let client: LaunchctlClient

    public init(env: Env, client: LaunchctlClient = SystemLaunchctl()) {
        self.env = env
        self.client = client
    }

    /// Starts the registered job through launchd (the real environment) and waits for it to finish.
    public func runNow(_ s: Service, timeout: TimeInterval = 60) throws -> RunResult {
        let target = env.serviceTarget(s.domain, s.label)
        let before = client.state(target)
        guard before.loaded else {
            throw SyncError(message: "\(s.label) is not loaded in \(env.domainTarget(s.domain)); run `launchkit sync` first")
        }
        let r = client.launchctl(["kickstart", target])
        if !r.ok { throw SyncError(message: "kickstart \(target): \(r.message)") }
        return waitForRun(target, after: before.runs ?? 0, timeout: timeout)
    }

    func waitForRun(_ target: String, after runs: Int, timeout: TimeInterval) -> RunResult {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let st = client.state(target)
            if (st.runs ?? 0) > runs && !st.running {
                return RunResult(exitCode: st.lastExit, timedOut: false, runs: st.runs)
            }
            usleep(200_000)
        }
        let st = client.state(target)
        return RunResult(exitCode: nil, timedOut: true, runs: st.runs)
    }

    public struct StartResult {
        public var running = false
        public var pid: Int?
        public var exitCode: Int?
        public var alreadyRunning = false

        public var failed: Bool { !running && exitCode != nil && exitCode != 0 }
        public var summary: String {
            if alreadyRunning { return "already running" + (pid.map { ", pid \($0)" } ?? "") }
            if running { return "running" + (pid.map { ", pid \($0)" } ?? "") }
            if let code = exitCode { return code == 0 ? "finished, exit code 0" : "exited with code \(code), see logs" }
            return "not running yet (launchd spaces starts of one job at least 10 s apart)"
        }
    }

    /// Loads the service if it was stopped, starts it, and reports whether it stays up (servers) or how it exited (jobs).
    public func start(_ s: Service) throws -> StartResult {
        let target = env.serviceTarget(s.domain, s.label)
        let before = client.state(target)
        if before.loaded && before.running { return StartResult(running: true, pid: before.pid, alreadyRunning: true) }
        var baseline = before.runs ?? 0
        if !before.loaded {
            guard s.enabled else { throw SyncError(message: "\(s.label) is disabled in config; enable it first") }
            let path = env.plistPath(s)
            guard FileManager.default.fileExists(atPath: path) else { throw SyncError(message: "\(s.label) has no plist yet; sync first") }
            try Executor(env: env, client: client).perform(.bootstrap(domainTarget: env.domainTarget(s.domain), path: path), domain: s.domain, config: Config())
            baseline = 0
            usleep(300_000)
            let st = client.state(target)
            if !st.running && (st.runs ?? 0) == 0 { _ = client.launchctl(["kickstart", target]) }   // no RunAtLoad/KeepAlive
        } else {
            let r = client.launchctl(["kickstart", target])
            if !r.ok { throw SyncError(message: "kickstart \(target): \(r.message)") }
        }
        return settle(s, target: target, baseline: baseline)
    }

    /// Unloads the service: it stays down (KeepAlive cannot revive it) until Start, Sync or the next login/boot.
    public func stop(_ s: Service) throws {
        let target = env.serviceTarget(s.domain, s.label)
        guard client.state(target).loaded else { return }
        if let f = Executor(env: env, client: client).bootout([target]).first {
            throw SyncError(message: "could not stop \(f.key): \(f.value)")
        }
    }

    public func restart(_ s: Service) throws -> StartResult {
        let target = env.serviceTarget(s.domain, s.label)
        let before = client.state(target)
        guard before.loaded else { return try start(s) }
        let r = client.launchctl(["kickstart", "-k", target])
        if !r.ok { throw SyncError(message: "kickstart -k \(target): \(r.message)") }
        return settle(s, target: target, baseline: before.runs ?? 0, oldPid: before.pid)
    }

    private func settle(_ s: Service, target: String, baseline: Int, oldPid: Int? = nil) -> StartResult {
        let deadline = Date().addingTimeInterval(s.isLongRunning ? 15 : 60)
        var upSince: Date?
        var last = JobState()
        while Date() < deadline {
            last = client.state(target)
            let fresh = last.running && last.pid != nil && last.pid != oldPid
            if fresh {
                if upSince == nil { upSince = Date() }
                // A server counts as started once it has stayed up for two seconds.
                if s.isLongRunning, let t = upSince, Date().timeIntervalSince(t) >= 2 { break }
            } else {
                upSince = nil
                if !last.running && (last.runs ?? 0) > baseline && !s.isLongRunning {
                    return StartResult(exitCode: last.lastExit ?? 0)
                }
            }
            usleep(200_000)
        }
        if last.running && last.pid != oldPid { return StartResult(running: true, pid: last.pid) }
        if (last.runs ?? 0) > baseline { return StartResult(exitCode: last.lastExit) }
        return StartResult()
    }

    public struct HealthResult: Equatable {
        public var exitCode: Int32
        public var output: String
        public var seconds: Double
        public var healthy: Bool { exitCode == 0 }
    }

    /// Runs a health-check command once, the way its launchd job would: in /bin/sh with launchd's
    /// minimal environment, so a command which only works with the PATH of your shell fails here
    /// too. Only the check: nothing is restarted, whatever the result.
    public func tryHealthcheck(_ command: String) -> HealthResult {
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": env.home]
        let started = Date()
        let r = Shell.run("/bin/sh", ["-c", "( \(command) ) 2>&1"], env: environment)
        return HealthResult(exitCode: r.status, output: (r.out + r.err).trimmingCharacters(in: .whitespacesAndNewlines),
                            seconds: Date().timeIntervalSince(started))
    }

    // MARK: files

    public struct FileRef: Equatable {
        public var title: String
        public var path: String
    }

    /// Every file that belongs to a service: where it is defined, what it runs, where it writes.
    public func files(_ s: Service) -> [FileRef] {
        var out = [FileRef(title: "config", path: env.configPath), FileRef(title: "plist", path: env.plistPath(s))]
        if let hc = s.healthcheckService(target: env.serviceTarget(s.domain, s.label)) {
            out.append(FileRef(title: "healthcheck plist", path: env.plistPath(hc)))
        }
        let stdout = s.expanded("StandardOutPath", home: env.home)?.stringValue
        let stderr = s.expanded("StandardErrorPath", home: env.home)?.stringValue
        if let o = stdout, o == stderr {
            out.append(FileRef(title: "log", path: o))
        } else {
            if let o = stdout { out.append(FileRef(title: "stdout log", path: o)) }
            if let e = stderr { out.append(FileRef(title: "stderr log", path: e)) }
        }
        let args = s.expanded("ProgramArguments", home: env.home)?.stringArray ?? []
        if let exe = s.expanded("Program", home: env.home)?.stringValue ?? args.first {
            if Inspector.interpreters.contains((exe as NSString).lastPathComponent),
               let script = args.dropFirst().first(where: { !$0.hasPrefix("-") }), script.hasPrefix("/") {
                out.append(FileRef(title: "script", path: script))
            } else {
                out.append(FileRef(title: "program", path: exe))
            }
        }
        if let wd = s.expanded("WorkingDirectory", home: env.home)?.stringValue {
            out.append(FileRef(title: "working directory", path: wd))
        }
        return out
    }

    /// Line to jump to: the end of a log, the service's entry in the config, otherwise the top.
    func line(for path: String, service s: Service?) -> Int {
        guard let s, let data = FileManager.default.contents(atPath: path) else { return 1 }
        if logPaths(s).contains(path) {
            return max(1, data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 })
        }
        if path == env.configPath, let text = String(data: data, encoding: .utf8) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if let i = lines.firstIndex(where: { $0.contains("Label: \(s.label)") || $0.contains("Label: \"\(s.label)\"") }) { return i + 1 }
        }
        return 1
    }

    /// `~/` inside an open command -> the home directory. The shell would not do it: in a command
    /// the path is usually quoted ("~/Apps/Visual Studio Code.app/...") or part of an url
    /// (file://~/project), and in both places a shell leaves `~` alone.
    /// Expanded only where a path can start: at the beginning, after a space, a quote, `=`, `:` or `file://`.
    public static func expandTilde(inCommand command: String, home: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"(^|[\s"'=:(]|file://)~(?=/)"#, options: [.anchorsMatchLines]) else { return command }
        let range = NSRange(command.startIndex..., in: command)
        return re.stringByReplacingMatches(in: command, range: range, withTemplate: "$1" + NSRegularExpression.escapedTemplate(for: home))
    }

    /// Which command opens a file. Files are always opened from a service (a row of its Files
    /// list, the config included): that service's `open_command`, typically opening the project
    /// of the service first. A service without one: nil, the default app is used.
    /// There is no global command on purpose: nothing is opened outside of a service.
    public func openCommand(for path: String, service s: Service?, config: Config) -> String? {
        guard let command = s?.openCommand, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Ops.expandTilde(inCommand: command, home: env.home)
    }

    /// Opens a file with the configured `open_command`, else with the default app.
    /// The command runs in /bin/sh with $ABSOLUTE_PATH_TO_FILE, $LINE, $COLUMN and $LABEL set.
    public func open(_ path: String, service s: Service?, config: Config) throws {
        guard FileManager.default.fileExists(atPath: path) else { throw SyncError(message: "\(path) does not exist (yet)") }
        guard let command = openCommand(for: path, service: s, config: config) else {
            let r = Shell.run("/usr/bin/open", [path])
            if !r.ok { throw SyncError(message: "open \(path): \(r.message)") }
            return
        }
        var environment = ProcessInfo.processInfo.environment
        environment["ABSOLUTE_PATH_TO_FILE"] = path
        environment["LINE"] = String(line(for: path, service: s))
        environment["COLUMN"] = "1"
        environment["LABEL"] = s?.label ?? ""
        environment["HOME"] = env.home
        let r = Shell.run("/bin/sh", ["-c", command], env: environment)
        if !r.ok { throw SyncError(message: "open_command failed (exit \(r.status)): \(r.message)\n\n\(command)") }
    }

    public func reveal(_ path: String) throws {
        let fm = FileManager.default
        // A log that was never written has no file yet: show its directory instead.
        let target = fm.fileExists(atPath: path) ? path : (path as NSString).deletingLastPathComponent
        let r = Shell.run("/usr/bin/open", ["-R", target])
        if !r.ok { throw SyncError(message: "reveal \(target): \(r.message)") }
    }

    /// Runs the same command in the caller's own environment, for comparison with `runNow`.
    public func runDirect(_ s: Service) -> CmdResult {
        var args = s.expanded("ProgramArguments", home: env.home)?.stringArray ?? []
        let exe = s.expanded("Program", home: env.home)?.stringValue ?? args.first ?? ""
        if !args.isEmpty { args.removeFirst() }
        var environment = ProcessInfo.processInfo.environment
        if case .dict(let pairs)? = s.expanded("EnvironmentVariables", home: env.home) {
            for p in pairs { environment[p.key] = p.value.stringValue }
        }
        return Shell.run(exe, args, env: environment, cwd: s.expanded("WorkingDirectory", home: env.home)?.stringValue)
    }

    public func logPaths(_ s: Service) -> [String] {
        var out: [String] = []
        for key in ["StandardOutPath", "StandardErrorPath"] {
            if let p = s.expanded(key, home: env.home)?.stringValue, !out.contains(p) { out.append(p) }
        }
        return out
    }

    /// Empties the log files of a service. The files stay (launchd holds them open for appending
    /// and keeps writing at the new end), only their content goes. Not undoable.
    public func clearLogs(_ s: Service) throws {
        for path in logPaths(s) where FileManager.default.fileExists(atPath: path) {
            guard let handle = FileHandle(forWritingAtPath: path) else {
                throw SyncError(message: "cannot write \(path) (owned by another user?)")
            }
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
        }
    }

    /// Terminal color codes (ESC [ ... m and similar) make a log unreadable outside of a terminal.
    public static func stripANSI(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }

    public static func tail(_ path: String, lines: Int = 200) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let chunk: UInt64 = 256 * 1024
        try? handle.seek(toOffset: size > chunk ? size - chunk : 0)
        let text = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        return all.suffix(lines + 1).joined(separator: "\n")
    }

    /// Lines about one label from launchd's own log: the place to look when a job never started.
    public func launchdLog(label: String, lines: Int = 100) -> String {
        let path = "/var/log/com.apple.xpc.launchd/launchd.log"
        let r = Shell.run("/usr/bin/grep", ["-F", label, path])
        if r.status > 1 { return "cannot read \(path): \(r.message)" }
        return r.out.split(separator: "\n").suffix(lines).joined(separator: "\n")
    }

    public struct SimulationRow {
        public var label: String
        public var loaded: Bool
        public var runs: Int
        public var exitCode: Int?
        public var running: Bool
        public var error: String?
    }

    /// What launchd does at login (user) or boot (system): load every enabled plist of the domain afresh.
    /// Network, volumes and Keychain are already available, which a real cold start does not guarantee.
    public func simulate(_ config: Config, domain: Domain, settle: TimeInterval = 3, log: (String) -> Void = { _ in }) -> [SimulationRow] {
        let services = config.services.filter { $0.domain == domain && $0.enabled }
        let exec = Executor(env: env, client: client)
        var errors: [String: String] = [:]
        let loaded = services.map { env.serviceTarget(domain, $0.label) }.filter { client.state($0).loaded }
        if !loaded.isEmpty { log("unload \(loaded.count) loaded service(s)") }
        for (target, message) in exec.bootout(loaded) {
            errors[String(target.split(separator: "/").last ?? "")] = "could not unload: \(message)"
        }
        for s in services where errors[s.label] == nil {
            do {
                log("load \(s.label)")
                try exec.perform(.bootstrap(domainTarget: env.domainTarget(domain), path: env.plistPath(s)), domain: domain, config: config)
            } catch { errors[s.label] = "\(error)" }
        }
        Thread.sleep(forTimeInterval: settle)
        return services.map { s in
            let st = client.state(env.serviceTarget(domain, s.label))
            return SimulationRow(label: s.label, loaded: st.loaded, runs: st.runs ?? 0, exitCode: st.lastExit, running: st.running, error: errors[s.label])
        }
    }
}
