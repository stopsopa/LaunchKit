import Foundation

public enum Action: Equatable {
    case backup(path: String)
    case write(label: String)
    case fixPermissions(path: String, domain: Domain)
    case bootout(target: String)
    case enable(target: String)
    case disable(target: String)
    case bootstrap(domainTarget: String, path: String)
    case remove(path: String)

    public func describe(_ env: Env) -> String {
        switch self {
        case .backup(let p): return "back up existing \(env.abbreviate(p))"
        case .write(let l): return "write \(l).plist from config"
        case .fixPermissions(let p, let d): return "fix owner/mode of \(env.abbreviate(p)) (\(d == .system ? "root:wheel " : "")644)"
        case .bootout(let t): return "unload \(t)"
        case .enable(let t): return "enable \(t)"
        case .disable(let t): return "disable \(t)"
        case .bootstrap(let d, _): return "load into \(d) (RunAtLoad jobs start now)"
        case .remove(let p): return "delete \(env.abbreviate(p))"
        }
    }
}

public struct PlanItem: Equatable {
    public var label: String
    public var domain: Domain
    public var actions: [Action]
}

public struct SyncError: Error, CustomStringConvertible {
    public let message: String
    public init(message: String) { self.message = message }
    public var description: String { message }
}

public enum Planner {
    /// Pure: what has to happen so launchd matches the config. Empty result = everything in sync.
    ///
    /// `adopt: false` leaves alone a plist which already equals the config but was not written by
    /// LaunchKit (hand-written, maybe with its own comments). Rewriting such a file is only wanted
    /// when the user asked to sync it, not as a side effect of saving another service.
    public static func plan(reports: [ServiceReport], orphans: [Orphan], env: Env,
                            domains: Set<Domain> = [.user, .system], only: Set<String>? = nil, adopt: Bool = true) -> [PlanItem] {
        var items: [PlanItem] = []
        for r in reports where domains.contains(r.service.domain) && (only?.contains(r.label) ?? true) {
            // Never act on a service whose config is invalid.
            if r.service.validate().contains(where: { $0.level == .fail }) { continue }
            if r.checks.contains(where: { $0.name == "config" && $0.level == .fail }) { continue }
            let s = r.service
            let target = env.serviceTarget(s.domain, s.label)
            var actions: [Action] = []
            let contentChanged = r.sync != .inSync
            if contentChanged || (!r.marked && adopt) {
                if r.sync != .missing && !r.marked { actions.append(.backup(path: r.plistPath)) }
                actions.append(.write(label: s.label))
            } else if !r.permissionsOK {
                actions.append(.fixPermissions(path: r.plistPath, domain: s.domain))
            }
            let reload = contentChanged || !r.loadedMatchesFile || !r.permissionsOK
            if s.enabled {
                if r.job.loaded && reload { actions.append(.bootout(target: target)) }
                if r.disabled { actions.append(.enable(target: target)) }
                if !r.job.loaded || reload {
                    actions.append(.bootstrap(domainTarget: env.domainTarget(s.domain), path: r.plistPath))
                }
            } else {
                if r.job.loaded { actions.append(.bootout(target: target)) }
                if !r.disabled { actions.append(.disable(target: target)) }
            }
            if !actions.isEmpty { items.append(PlanItem(label: s.label, domain: s.domain, actions: actions)) }
        }
        if only == nil {
            for o in orphans where domains.contains(o.domain) {
                var actions: [Action] = []
                if o.loaded { actions.append(.bootout(target: env.serviceTarget(o.domain, o.label))) }
                actions.append(.remove(path: o.path))
                items.append(PlanItem(label: o.label + " (removed from config)", domain: o.domain, actions: actions))
            }
        }
        return items
    }
}

public struct Executor {
    public let env: Env
    public let client: LaunchctlClient
    public var log: (String) -> Void

    public init(env: Env, client: LaunchctlClient = SystemLaunchctl(), log: @escaping (String) -> Void = { _ in }) {
        self.env = env
        self.client = client
        self.log = log
    }

    public func execute(_ plan: [PlanItem], config: Config) throws {
        for item in plan {
            if item.domain == .system && !env.isRoot {
                throw SyncError(message: "\(item.label): system domain needs root (sudo launchkit sync --system)")
            }
            for action in item.actions {
                log("\(item.label): \(action.describe(env))")
                try perform(action, domain: item.domain, config: config)
            }
        }
    }

    func perform(_ action: Action, domain: Domain, config: Config) throws {
        let fm = FileManager.default
        switch action {
        case .backup(let path):
            try fm.createDirectory(atPath: env.backupsDir, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            let dest = env.backupsDir + "/" + (path as NSString).lastPathComponent + "." + f.string(from: Date())
            try? fm.removeItem(atPath: dest)
            try fm.copyItem(atPath: path, toPath: dest)
            log("  saved \(env.abbreviate(dest))")
        case .write(let label):
            guard let s = config.service(label) else { throw SyncError(message: "\(label): not in config") }
            let path = env.plistPath(s)
            let xml = try PlistGenerator.generate(s, env: env)
            try fm.createDirectory(atPath: env.plistDir(s.domain), withIntermediateDirectories: true)
            try xml.write(toFile: path, atomically: true, encoding: .utf8)
            try setPermissions(path, domain: s.domain)
            let lint = Shell.run("/usr/bin/plutil", ["-lint", path])
            if !lint.ok { throw SyncError(message: "\(label): generated plist rejected by plutil: \(lint.message)") }
        case .fixPermissions(let path, let d):
            try setPermissions(path, domain: d)
        case .bootout(let target):
            let failed = bootout([target])
            if let f = failed.first { throw SyncError(message: "could not unload \(f.key): \(f.value)") }
        case .enable(let target):
            let r = client.launchctl(["enable", target])
            if !r.ok { throw SyncError(message: "enable \(target): \(r.message)") }
        case .disable(let target):
            let r = client.launchctl(["disable", target])
            if !r.ok { throw SyncError(message: "disable \(target): \(r.message)") }
        case .bootstrap(let domainTarget, let path):
            var r = client.launchctl(["bootstrap", domainTarget, path])
            var tries = 0
            while !r.ok && tries < 4 {
                usleep(500_000)
                tries += 1
                r = client.launchctl(["bootstrap", domainTarget, path])
            }
            if !r.ok {
                // launchd answers "5: Input/output error" for very different causes, so find the real one.
                let label = String((path as NSString).lastPathComponent.dropLast(6))
                let target = domainTarget + "/" + label
                // 1. it is loaded after all (somebody else loaded it meanwhile): that is what was wanted
                if client.state(target).loaded { return }
                var msg = "Could not load \(label) into launchd (\(r.message))."
                if client.disabledLabels(domainTarget).contains(label) {
                    // 2. disabled in launchd's own list
                    msg += "\n\nCause: launchd has it marked as disabled. Press Sync for this service (it enables and loads it), or run: launchctl enable \(target)"
                } else if let (dict, _) = PlistGenerator.read(path: path), (dict["Label"] as? String) != label {
                    // 3. file name and Label disagree
                    msg += "\n\nCause: the plist \(env.abbreviate(path)) has another Label inside than its file name. Press Sync to regenerate it."
                } else if PlistGenerator.read(path: path) == nil {
                    msg += "\n\nCause: the plist \(env.abbreviate(path)) is missing or cannot be parsed. Press Sync to regenerate it."
                } else {
                    // 4. nothing we can see: the remaining known cause is the switch in System Settings
                    msg += "\n\nNo cause found in the plist or in launchd's disabled list. The remaining known one: \(Executor.loginItemsHint)"
                }
                throw SyncError(message: msg)
            }
        case .remove(let path):
            try fm.removeItem(atPath: path)
        }
    }

    /// Unloads jobs and waits until launchd has really let go of them: unloading is asynchronous
    /// (a job started less than ~10 s ago lingers), and a bootstrap before that fails.
    /// Returns the targets that are still loaded, with launchctl's message.
    @discardableResult
    public func bootout(_ targets: [String], timeout: TimeInterval = 20) -> [String: String] {
        var messages: [String: String] = [:]
        for t in targets { messages[t] = client.launchctl(["bootout", t]).message }
        var left = targets
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            left = left.filter { client.state($0).loaded }
            if left.isEmpty || Date() > deadline { break }
            usleep(100_000)
        }
        return messages.filter { left.contains($0.key) }
    }

    /// What exactly to look for in System Settings. The app offers its "Login Items…" button only
    /// for messages which contain this text.
    public static let loginItemsHint = "System Settings → General → Login Items & Extensions → section \"App Background Activity\": find the entry named after the program this service runs (for a script: \"bash\" or \"sh\", \"Item from unidentified developer\") and make sure its switch is ON. If all are on, there is nothing to change there."

    func setPermissions(_ path: String, domain: Domain) throws {
        var attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o644]
        if domain == .system {
            attrs[.ownerAccountID] = 0
            attrs[.groupOwnerAccountID] = 0
        }
        try FileManager.default.setAttributes(attrs, ofItemAtPath: path)
    }
}
