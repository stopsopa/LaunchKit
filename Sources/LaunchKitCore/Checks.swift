import Foundation

public struct Check: Equatable {
    public let name: String
    public let level: Level
    public let message: String
    public init(_ name: String, _ level: Level, _ message: String) {
        self.name = name
        self.level = level
        self.message = message
    }
}

public enum SyncState: Equatable {
    case inSync
    case differs([String])
    case missing
    case unreadable

    public var title: String {
        switch self {
        case .inSync: return "in sync"
        case .differs: return "differs"
        case .missing: return "missing"
        case .unreadable: return "unreadable"
        }
    }
}

public struct ServiceReport {
    public var service: Service
    public var plistPath: String
    public var sync: SyncState
    /// The plist carries the LaunchKit marker.
    public var marked: Bool
    public var permissionsOK: Bool
    public var loadedMatchesFile: Bool
    /// Disabled in launchd's override database.
    public var disabled: Bool
    public var job: JobState
    public var checks: [Check]
    /// Result of the service's health check ("healthy", "FAILING", ...), set by `Inspector.grouped`.
    /// nil = the service has none.
    public var health: String? = nil

    public var label: String { service.label }
    public var healthFailing: Bool { health == "FAILING" }
    public var level: Level { checks.map(\.level).max() ?? .ok }

    public var stateSummary: String {
        if !service.enabled { return job.loaded ? "disabled in config, still loaded" : "disabled" }
        guard job.loaded else { return sync == .inSync ? "stopped" : "not loaded" }
        var parts = [job.running ? "running" : "idle"]
        if let runs = job.runs { parts.append("runs \(runs)") }
        if let code = job.lastExit { parts.append("last exit \(code)") }
        return parts.joined(separator: ", ")
    }
}

public struct Orphan: Equatable {
    public var domain: Domain
    public var label: String
    public var path: String
    public var loaded: Bool
}

public struct Inspector {
    public let env: Env
    public let client: LaunchctlClient

    public init(env: Env, client: LaunchctlClient = SystemLaunchctl()) {
        self.env = env
        self.client = client
    }

    public func reports(_ config: Config) -> [ServiceReport] {
        var disabled: [Domain: Set<String>] = [:]
        for d in Set(config.services.map(\.domain)) {
            disabled[d] = client.disabledLabels(env.domainTarget(d))
        }
        let configIssues = config.validate()
        return config.services.map { s in
            var r = report(s, disabled: disabled[s.domain] ?? [])
            for issue in configIssues where issue.message.contains("Label \(s.label) ") {
                r.checks.insert(Check("config", issue.level, issue.message), at: 0)
            }
            return r
        }
    }

    /// One report per service you defined. A health check is a second launchd job, but for the
    /// user it is a setting of its service, not another service: its report is folded into the
    /// parent (`health` + its problems as "healthcheck" checks) and removed from the list.
    /// The planner still needs the flat list from `reports`, because both jobs have to be synced.
    public static func grouped(_ reports: [ServiceReport]) -> [ServiceReport] {
        var out = reports.filter { $0.service.derivedFrom == nil }
        for hc in reports {
            guard let parent = hc.service.derivedFrom, let i = out.firstIndex(where: { $0.label == parent }) else { continue }
            let health: String
            if !out[i].service.enabled { health = "off" }
            else if !hc.job.loaded { health = "not loaded" }
            else if (hc.job.runs ?? 0) == 0 { health = "not checked yet" }
            else if hc.job.lastExit == 0 { health = "healthy" }
            else { health = "FAILING" }
            out[i].health = health
            for c in hc.checks where c.name != "config" && c.name != "restart" && c.name != "program" && (c.level >= .warn || c.name == "state") {
                out[i].checks.append(Check("healthcheck", c.level, (c.name == "state" ? "" : "its launchd job (\(hc.label)): ") + c.message))
            }
        }
        return out
    }

    public func report(_ s: Service, disabled: Set<String>) -> ServiceReport {
        let fm = FileManager.default
        let path = env.plistPath(s)
        let expected = s.expandedPlist(home: env.home)
        var checks: [Check] = []

        // config
        let issues = s.validate()
        for i in issues { checks.append(Check("config", i.level, i.message)) }
        if !issues.contains(where: { $0.level >= .warn }) { checks.append(Check("config", .ok, "valid")) }
        if let parent = s.derivedFrom { checks.append(Check("config", .info, "generated from the `healthcheck:` key of \(parent); edit it there")) }
        if let h = s.healthcheck {
            checks.append(Check("healthcheck", .info, "every \(h.interval) s: `\(h.command)`; restart after \(h.retries) failures"))
        } else if s.isLongRunning {
            checks.append(Check("healthcheck", .info, "none: launchd restarts this only when the process exits, not when it hangs. Add `healthcheck:` to cover that"))
        }

        // in sync
        var sync = SyncState.missing
        var marked = false
        if fm.fileExists(atPath: path) {
            if let (dict, m) = PlistGenerator.read(path: path) {
                marked = m
                let d = PlistGenerator.diff(expected: expected, actual: dict)
                sync = d.isEmpty ? .inSync : .differs(d)
            } else {
                sync = .unreadable
            }
        }
        switch sync {
        case .inSync:
            checks.append(marked
                ? Check("sync", .ok, "plist matches config")
                : Check("sync", .info, "plist matches config but was not generated by LaunchKit (sync will adopt it, keeping a backup)"))
        case .differs(let d):
            checks.append(Check("sync", .fail, "plist differs from config:\n  " + d.joined(separator: "\n  ")))
        case .missing:
            checks.append(Check("sync", .fail, "plist not generated yet: \(env.abbreviate(path))"))
        case .unreadable:
            checks.append(Check("sync", .fail, "plist exists but cannot be parsed: \(env.abbreviate(path))"))
        }

        // permissions
        var permissionsOK = true
        if sync != .missing, let attrs = try? fm.attributesOfItem(atPath: path) {
            let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value ?? 0
            let group = (attrs[.groupOwnerAccountID] as? NSNumber)?.uint32Value ?? 0
            let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            var problems: [String] = []
            let wantOwner: UInt32 = s.domain == .user ? env.uid : 0
            if owner != wantOwner { problems.append("owner is uid \(owner), must be \(wantOwner)") }
            if s.domain == .system && group != 0 { problems.append("group is gid \(group), must be wheel (0)") }
            if mode & 0o022 != 0 { problems.append("mode \(String(mode, radix: 8)) is group/world-writable, must be 644") }
            permissionsOK = problems.isEmpty
            checks.append(permissionsOK
                ? Check("permissions", .ok, "owner and mode \(String(mode, radix: 8)) accepted by launchd")
                : Check("permissions", .fail, "launchd will refuse this plist: " + problems.joined(separator: "; ")))
        }

        // program
        checks += programChecks(s)

        // state
        let job = client.state(env.serviceTarget(s.domain, s.label))
        let isDisabled = disabled.contains(s.label)
        var loadedMatches = true
        if job.loaded {
            var stale: [String] = []
            // `launchctl print` shows one argument per line, so an argument which itself has several
            // lines (an inline script) comes back as several: compare line by line, blanks aside.
            func lines(_ args: [String]) -> [String] {
                args.flatMap { $0.split(separator: "\n", omittingEmptySubsequences: false) }
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            if let args = s.expanded("ProgramArguments", home: env.home)?.stringArray, lines(args) != lines(job.arguments) {
                stale.append("arguments")
            } else if s["ProgramArguments"] == nil, let p = s.expanded("Program", home: env.home)?.stringValue, p != job.program {
                stale.append("program")
            }
            if let p = s.expanded("StandardOutPath", home: env.home)?.stringValue, p != job.stdoutPath { stale.append("stdout path") }
            if let p = s.expanded("StandardErrorPath", home: env.home)?.stringValue, p != job.stderrPath { stale.append("stderr path") }
            loadedMatches = stale.isEmpty
            if !loadedMatches {
                checks.append(Check("loaded", .fail, "launchd is running an older definition (\(stale.joined(separator: ", ")) differ): needs reload"))
            }
        }
        if s.enabled {
            if isDisabled {
                checks.append(Check("state", .fail, "enabled in config but disabled in launchd"))
            } else if !job.loaded {
                checks.append(sync == .inSync
                    ? Check("state", .warn, "stopped: not loaded in \(env.domainTarget(s.domain)). Start or Sync loads it now; launchd loads it anyway at next \(s.domain == .user ? "login" : "boot")")
                    : Check("state", .fail, "not loaded in \(env.domainTarget(s.domain))"))
            } else if job.running {
                checks.append(Check("state", .ok, "running" + (job.pid.map { ", pid \($0)" } ?? "") + ", started \(job.runs ?? 0)× since load"))
            } else if s.derivedFrom != nil, let code = job.lastExit, code != 0 {
                checks.append(Check("state", .warn, "last health check FAILED and \(s.derivedFrom!) was restarted (checks run: \(job.runs ?? 0))"))
            } else if s.derivedFrom != nil, (job.runs ?? 0) > 0 {
                checks.append(Check("state", .ok, "healthy at the last check (checks run since load: \(job.runs ?? 0))"))
            } else if s.isLongRunning {
                checks.append(Check("state", .warn, "not running right now although launchd keeps it alive (started \(job.runs ?? 0)×, last exit code \(job.lastExit.map(String.init) ?? "-")). If it keeps exiting it is crash-looping: see Logs"))
            } else if let code = job.lastExit, code != 0 {
                checks.append(Check("state", .warn, "loaded, last exit code \(code) (runs: \(job.runs ?? 0))"))
            } else if (job.runs ?? 0) == 0 {
                checks.append(Check("state", .info, "loaded, has not run since it was loaded"))
            } else {
                checks.append(Check("state", .ok, "loaded, ran \(job.runs ?? 0)× since load, last exit code \(job.lastExit ?? 0)"))
            }
        } else {
            if job.loaded {
                checks.append(Check("state", .fail, "disabled in config but still loaded"))
            } else if !isDisabled {
                checks.append(Check("state", .fail, "disabled in config but launchd would load it at next \(s.domain == .user ? "login" : "boot")"))
            } else {
                checks.append(Check("state", .ok, "disabled"))
            }
        }

        checks.append(Check("restart", .info, s.restartPolicy))

        return ServiceReport(service: s, plistPath: path, sync: sync, marked: marked, permissionsOK: permissionsOK,
                             loadedMatchesFile: loadedMatches, disabled: isDisabled, job: job, checks: checks)
    }

    static let interpreters: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "python", "python3", "ruby", "perl", "node", "osascript", "env"]

    func programChecks(_ s: Service) -> [Check] {
        let fm = FileManager.default
        var checks: [Check] = []
        let args = s.expanded("ProgramArguments", home: env.home)?.stringArray ?? []
        guard let exe = s.expanded("Program", home: env.home)?.stringValue ?? args.first else { return [] }

        var files: [String] = [exe]
        var problems = false
        if !exe.hasPrefix("/") {
            checks.append(Check("program", .fail, "\(exe): must be an absolute path (launchd's PATH is /usr/bin:/bin:/usr/sbin:/sbin)"))
            problems = true
        } else if !fm.fileExists(atPath: exe) {
            checks.append(Check("program", .fail, "\(exe): does not exist"))
            problems = true
        } else if !fm.isExecutableFile(atPath: exe) {
            checks.append(Check("program", .fail, "\(exe): not executable (chmod +x)"))
            problems = true
        }
        if exe.contains("/.asdf/shims/") || exe.contains("/.nvm/") && exe.hasSuffix("/nvm.sh") {
            checks.append(Check("program", .warn, "\(exe): version-manager shim. It depends on your shell setup, which launchd does not have. Use the real binary (`asdf which node`) instead"))
        }
        // First path-like argument of an interpreter is the script.
        if Inspector.interpreters.contains((exe as NSString).lastPathComponent),
           let script = args.dropFirst().first(where: { !$0.hasPrefix("-") }), script.hasPrefix("/") {
            files.append(script)
            if !fm.isReadableFile(atPath: script) {
                checks.append(Check("program", .fail, "\(script): script does not exist or is not readable"))
                problems = true
            }
        }
        for key in ["StandardOutPath", "StandardErrorPath"] {
            guard let p = s.expanded(key, home: env.home)?.stringValue else { continue }
            let dir = (p as NSString).deletingLastPathComponent
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: dir, isDirectory: &isDir) || !isDir.boolValue {
                checks.append(Check("program", .fail, "\(key): directory \(dir) does not exist, launchd will not create it"))
                problems = true
            } else if s.domain == .user && !fm.isWritableFile(atPath: dir) {
                checks.append(Check("program", .fail, "\(key): directory \(dir) is not writable"))
                problems = true
            }
        }
        if let wd = s.expanded("WorkingDirectory", home: env.home)?.stringValue {
            files.append(wd)
            if !fm.fileExists(atPath: wd) {
                checks.append(Check("program", .fail, "WorkingDirectory \(wd) does not exist"))
                problems = true
            }
        }
        if !problems { checks.append(Check("program", .ok, "executable, script and log directories are in place")) }
        if s["StandardOutPath"] == nil && s["StandardErrorPath"] == nil {
            checks.append(Check("program", .info, "no StandardOutPath/StandardErrorPath: output is discarded, nothing to show in logs"))
        }

        for f in files where fm.fileExists(atPath: f) && getxattr(f, "com.apple.quarantine", nil, 0, 0, 0) >= 0 {
            checks.append(Check("program", .warn, "\(f): has the quarantine attribute, Gatekeeper may block it (xattr -d com.apple.quarantine)"))
        }

        // privacy (TCC)
        let protected = ["Documents", "Desktop", "Downloads", "Library/Mobile Documents"].map { env.home + "/" + $0 + "/" } + ["/Volumes/"]
        for f in files {
            if let hit = protected.first(where: { f.hasPrefix($0) }) {
                checks.append(Check("privacy", .warn, "\(f): under \(env.abbreviate(hit)), macOS privacy protection can block launchd jobs there without any prompt"))
            }
        }

        // root safety
        if s.domain == .system {
            var unsafe = false
            for f in files where fm.fileExists(atPath: f) {
                guard let attrs = try? fm.attributesOfItem(atPath: f) else { continue }
                let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value ?? 0
                let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
                if owner != 0 || mode & 0o022 != 0 {
                    unsafe = true
                    checks.append(Check("root safety", .fail, "\(f): runs as root but can be modified without root (owner uid \(owner), mode \(String(mode, radix: 8))). Move it to a root-owned location."))
                }
            }
            if !unsafe { checks.append(Check("root safety", .ok, "everything this daemon runs is root-owned")) }
            checks.append(Check("root safety", .info, "system domain: runs at boot as root, without your Keychain, ssh-agent or GUI session"))
        }
        return checks
    }

    /// Plists LaunchKit generated earlier whose service is no longer in the config.
    public func orphans(_ config: Config) -> [Orphan] {
        var out: [Orphan] = []
        for domain in Domain.allCases {
            let dir = env.plistDir(domain)
            let wanted = Set(config.services.filter { $0.domain == domain }.map { $0.label + ".plist" })
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
            for name in names.sorted() where name.hasSuffix(".plist") && !wanted.contains(name) {
                let path = dir + "/" + name
                guard let (dict, marked) = PlistGenerator.read(path: path), marked else { continue }
                let label = dict["Label"] as? String ?? String(name.dropLast(6))
                out.append(Orphan(domain: domain, label: label, path: path,
                                  loaded: client.state(env.serviceTarget(domain, label)).loaded))
            }
        }
        return out
    }
}
