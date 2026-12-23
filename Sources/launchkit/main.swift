import ArgumentParser
import Foundation
import LaunchKitCore

struct Common: ParsableArguments {
    @Option(help: "Path to config.yaml (default: ~/.launchkit/config.yaml).")
    var config: String?

    @Option(help: "Home directory that `~` expands to (default: yours, also under sudo).")
    var home: String?

    var env: Env { Env.detect(home: home, config: config) }

    func load() throws -> (Env, Config) {
        let env = self.env
        guard FileManager.default.fileExists(atPath: env.configPath) else {
            throw Failure("no config at \(env.configPath) — create it with `launchkit init`")
        }
        return (env, try Config.load(path: env.configPath).resolved(env))
    }

    func service(_ label: String, in config: Config) throws -> Service {
        guard let s = config.service(label) else {
            throw Failure("no service with Label \(label) in config (have: \(config.services.map(\.label).joined(separator: ", ")))")
        }
        return s
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

let tty = isatty(1) != 0
func paint(_ s: String, _ code: String) -> String { tty ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
func mark(_ level: Level) -> String {
    switch level {
    case .ok: return paint("ok  ", "32")
    case .info: return paint("info", "36")
    case .warn: return paint("warn", "33")
    case .fail: return paint("FAIL", "31")
    }
}

func table(_ rows: [[String]]) {
    guard let first = rows.first else { return }
    var widths = [Int](repeating: 0, count: first.count)
    for row in rows { for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.count) } }
    for (n, row) in rows.enumerated() {
        let line = row.enumerated().map { i, c in i == row.count - 1 ? c : c.padding(toLength: widths[i], withPad: " ", startingAt: 0) }.joined(separator: "  ")
        print(n == 0 ? paint(line, "1") : line)
    }
}

func printPlan(_ plan: [PlanItem], env: Env) {
    for item in plan {
        print(paint("\(item.label)", "1") + " [\(item.domain.rawValue)]")
        for a in item.actions { print("  - \(a.describe(env))") }
    }
}

/// Mentions pending work in the domain this invocation cannot touch.
func noteOtherDomain(reports: [ServiceReport], orphans: [Orphan], env: Env, handled: Domain) {
    let other: Domain = handled == .user ? .system : .user
    let pending = Planner.plan(reports: reports, orphans: orphans, env: env, domains: [other])
    guard !pending.isEmpty else { return }
    let cmd = other == .system ? "sudo launchkit sync --system" : "launchkit sync"
    print(paint("\n\(pending.count) \(other.rawValue)-domain service(s) also need syncing: \(cmd)", "33"))
}

struct LaunchKit: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "launchkit",
        abstract: "Run scripts at login or boot through launchd, driven by one config file.",
        version: BuildInfo.label,
        subcommands: [Status.self, CheckCmd.self, Sync.self, Enable.self, Disable.self, Start.self, Stop.self, Restart.self, Run.self, Logs.self, Files.self, Open.self, Simulate.self, PlistCmd.self, Init.self],
        defaultSubcommand: Status.self
    )
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "One line per service: sync, permissions, launchd state.")
    @OptionGroup var common: Common
    @Argument(help: "Show a single service.") var label: String?
    @Flag(help: "Print launchd's own description of the service (launchctl print).") var raw = false

    func run() throws {
        let (env, config) = try common.load()
        let inspector = Inspector(env: env)
        if raw {
            guard let label else { throw Failure("--raw needs a Label") }
            let s = try common.service(label, in: config)
            let job = inspector.client.state(env.serviceTarget(s.domain, s.label))
            print(job.loaded ? job.raw : "\(label) is not loaded in \(env.domainTarget(s.domain))")
            return
        }
        var reports = Inspector.grouped(inspector.reports(config))
        if let label { _ = try common.service(label, in: config); reports = reports.filter { $0.label == label } }
        var rows = [["LABEL", "TYPE", "DOMAIN", "ENABLED", "PLIST", "PERMS", "HEALTH", "STATE", ""]]
        for r in reports {
            rows.append([r.label, r.service.kindTitle, r.service.domain.rawValue, r.service.enabled ? "yes" : "no", r.sync.title,
                         r.sync == .missing ? "-" : (r.permissionsOK ? "ok" : "BAD"), r.health ?? "-", r.stateSummary, mark(r.level)])
        }
        table(rows)
        for o in inspector.orphans(config) {
            print(paint("orphan: \(env.abbreviate(o.path)) is no longer in config (sync removes it)", "33"))
        }
        if reports.contains(where: { $0.level == .fail }) { print("\nDetails: launchkit check") }
    }
}

struct CheckCmd: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "check", abstract: "Run every check and explain what is wrong. Exit code 1 on any failure.")
    @OptionGroup var common: Common
    @Argument(help: "Check a single service.") var label: String?

    func run() throws {
        let (env, config) = try common.load()
        let inspector = Inspector(env: env)
        var failed = false
        for issue in config.validate() {
            print("\(mark(issue.level)) \(issue.message)")
            if issue.level == .fail { failed = true }
        }
        var reports = Inspector.grouped(inspector.reports(config))
        if let label { _ = try common.service(label, in: config); reports = reports.filter { $0.label == label } }
        for r in reports {
            print(paint(r.label, "1") + "  [\(r.service.domain.rawValue), \(r.service.enabled ? "enabled" : "disabled")]  \(env.abbreviate(r.plistPath))")
            for c in r.checks {
                let lines = c.message.split(separator: "\n", omittingEmptySubsequences: false)
                print("  \(mark(c.level)) \(c.name.padding(toLength: 12, withPad: " ", startingAt: 0)) \(lines[0])")
                for extra in lines.dropFirst() { print("       " + String(repeating: " ", count: 13) + extra) }
            }
            if r.level == .fail { failed = true }
        }
        let orphans = label == nil ? inspector.orphans(config) : []
        for o in orphans {
            print("\(mark(.warn)) orphan: \(env.abbreviate(o.path)) is no longer in config")
            failed = true
        }
        if failed {
            print("\nFix with: launchkit sync" + (reports.contains { $0.service.domain == .system } ? "   (system domain: sudo launchkit sync --system)" : ""))
            throw ExitCode(1)
        }
    }
}

struct Sync: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Regenerate plists from config and make launchd match. Shows the plan first.")
    @OptionGroup var common: Common
    @Argument(help: "Sync only these services.") var labels: [String] = []
    @Flag(help: "Act on the system domain (/Library/LaunchDaemons). Needs root.") var system = false
    @Flag(name: [.customLong("dry-run"), .customShort("n")], help: "Only show what would be done.") var dryRun = false
    @Flag(name: [.long, .short], help: "Do not ask for confirmation.") var yes = false

    func run() throws {
        let (env, config) = try common.load()
        let domain: Domain = system ? .system : .user
        if system && !env.isRoot && !dryRun { throw Failure("the system domain needs root: sudo launchkit sync --system") }
        if !system && env.isRoot { throw Failure("running as root without --system; user-domain services must be synced as yourself") }
        for l in labels { _ = try common.service(l, in: config) }
        let failures = config.validate().filter { $0.level == .fail }
        if !failures.isEmpty { throw Failure(failures.map(\.message).joined(separator: "\n")) }

        let inspector = Inspector(env: env)
        let reports = inspector.reports(config)
        let orphans = inspector.orphans(config)
        for r in reports where r.service.domain == domain && (labels.isEmpty || labels.contains(r.label)) {
            for c in r.checks where c.name == "config" && c.level == .fail {
                print("\(mark(.fail)) \(r.label.isEmpty ? "(no Label)" : r.label): \(c.message) — skipped")
            }
        }
        let plan = Planner.plan(reports: reports, orphans: orphans, env: env, domains: [domain], only: labels.isEmpty ? nil : Set(labels))
        if plan.isEmpty {
            print("\(domain.rawValue) domain: everything is in sync")
            noteOtherDomain(reports: reports, orphans: orphans, env: env, handled: domain)
            return
        }
        printPlan(plan, env: env)
        if dryRun { return }
        if !yes {
            print("\nApply? [y/N] ", terminator: "")
            guard let answer = readLine(), ["y", "yes"].contains(answer.lowercased()) else {
                print("nothing changed")
                return
            }
        }
        try Executor(env: env, log: { print("  " + $0) }).execute(plan, config: config)
        print(paint("done", "32"))
        noteOtherDomain(reports: reports, orphans: orphans, env: env, handled: domain)
    }
}

func setEnabled(_ enabled: Bool, label: String, common: Common) throws {
    var (env, config) = try common.load()
    guard let i = config.services.firstIndex(where: { $0.label == label }) else { _ = try common.service(label, in: config); return }
    if let parent = config.services[i].derivedFrom { throw Failure("\(label) is generated from the healthcheck of \(parent); enable/disable \(parent), or remove its `healthcheck:` key") }
    if config.services[i].enabled != enabled {
        config.services[i].enabled = enabled
        try config.save(path: env.configPath)
        config = config.resolved(env)
        print("config: \(label) enabled: \(enabled)  (previous file kept as config.yaml.bak)")
    }
    let s = config.services[i]
    if s.domain == .system && !env.isRoot {
        print("system domain: apply with  sudo launchkit sync --system")
        return
    }
    let inspector = Inspector(env: env)
    let plan = Planner.plan(reports: inspector.reports(config), orphans: [], env: env, domains: [s.domain], only: [label, label + Service.healthcheckSuffix])
    try Executor(env: env, log: { print("  " + $0) }).execute(plan, config: config)
    print("\(label): \(enabled ? "enabled" : "disabled")")
}

struct Enable: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Set enabled: true in config and load the service.")
    @OptionGroup var common: Common
    @Argument var label: String
    func run() throws { try setEnabled(true, label: label, common: common) }
}

struct Disable: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Set enabled: false in config and unload the service. It stays in config.")
    @OptionGroup var common: Common
    @Argument var label: String
    func run() throws { try setEnabled(false, label: label, common: common) }
}

/// Start/stop act on launchd directly, so they need to run as the right user for the domain.
func controllable(_ label: String, common: Common) throws -> (Env, Service) {
    let (env, config) = try common.load()
    let s = try common.service(label, in: config)
    if s.domain == .system && !env.isRoot { throw Failure("\(label) is in the system domain: run this with sudo") }
    if s.domain == .user && env.isRoot { throw Failure("\(label) is in the user domain: run this as yourself, not root") }
    return (env, s)
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a service (loading it first if it was stopped).")
    @OptionGroup var common: Common
    @Argument var label: String
    func run() throws {
        let (env, s) = try controllable(label, common: common)
        let r = try Ops(env: env).start(s)
        print("\(label): \(r.summary)")
        if r.failed { throw ExitCode(1) }
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop a service until the next start, sync or login/boot.",
        discussion: "Unloads it from launchd, so KeepAlive cannot revive it. To keep it off across logins use `disable`."
    )
    @OptionGroup var common: Common
    @Argument var label: String
    func run() throws {
        let (env, s) = try controllable(label, common: common)
        try Ops(env: env).stop(s)
        print("\(label): stopped (comes back with `launchkit start`, `launchkit sync` or the next \(s.domain == .user ? "login" : "boot"))")
    }
}

struct Restart: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Kill the running instance and start a fresh one.")
    @OptionGroup var common: Common
    @Argument var label: String
    func run() throws {
        let (env, s) = try controllable(label, common: common)
        let r = try Ops(env: env).restart(s)
        print("\(label): \(r.summary)")
        if r.failed { throw ExitCode(1) }
    }
}

struct Files: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List the files that belong to a service.")
    @OptionGroup var common: Common
    @Argument var label: String
    func run() throws {
        let (env, config) = try common.load()
        let s = try common.service(label, in: config)
        table([["FILE", "PATH", ""]] + Ops(env: env).files(s).map {
            [$0.title, $0.path, FileManager.default.fileExists(atPath: $0.path) ? "" : "(does not exist yet)"]
        })
    }
}

struct Open: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open one of a service's files with open_command from config (or the default app).",
        discussion: "FILE is a name from `launchkit files`: config, plist, log, \"stdout log\", script, …"
    )
    @OptionGroup var common: Common
    @Argument var label: String
    @Argument var file: String = "log"
    @Flag(help: "Show it in Finder instead.") var reveal = false
    func run() throws {
        let (env, config) = try common.load()
        let s = try common.service(label, in: config)
        let ops = Ops(env: env)
        let files = ops.files(s)
        guard let f = files.first(where: { $0.title == file }) ?? files.first(where: { $0.title.contains(file) }) else {
            throw Failure("\(label) has no file `\(file)` (have: \(files.map(\.title).joined(separator: ", ")))")
        }
        if reveal { try ops.reveal(f.path) } else { try ops.open(f.path, service: s, config: config) }
    }
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a service now, through launchd, and report its exit code.")
    @OptionGroup var common: Common
    @Argument var label: String
    @Flag(help: "Run the command in this shell instead of through launchd, to compare environments.") var direct = false
    @Option(help: "Seconds to wait for the job to finish.") var timeout: Double = 60

    func run() throws {
        let (env, config) = try common.load()
        let s = try common.service(label, in: config)
        let ops = Ops(env: env)
        if direct {
            print("running in this shell (your PATH and permissions, NOT what launchd gives the job)")
            let r = ops.runDirect(s)
            if !r.out.isEmpty { print(r.out, terminator: "") }
            if !r.err.isEmpty { FileHandle.standardError.write(Data(r.err.utf8)) }
            print("exit code \(r.status)")
            if r.status != 0 { throw ExitCode(1) }
            return
        }
        print("starting through launchd (it spaces starts of one job at least 10 s apart, so this can pause)…")
        let r = try ops.runNow(s, timeout: timeout)
        if r.timedOut {
            print("still running after \(Int(timeout))s (fine for a long-lived service) — launchkit status \(label)")
        } else {
            let code = r.exitCode ?? -1
            print("exit code " + (code == 0 ? paint("0", "32") : paint("\(code)", "31")) + "  (runs since load: \(r.runs ?? 0))")
        }
        for path in ops.logPaths(s) {
            print(paint("--- \(env.abbreviate(path))", "2"))
            print(Ops.tail(path, lines: 15))
        }
        if let code = r.exitCode, code != 0 { throw ExitCode(1) }
    }
}

struct Logs: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show a service's StandardOutPath/StandardErrorPath, or launchd's own log about it.")
    @OptionGroup var common: Common
    @Argument var label: String
    @Flag(name: [.long, .short], help: "Keep following the log.") var follow = false
    @Option(name: [.customShort("n"), .long], help: "Number of lines.") var lines = 50
    @Flag(help: "Show launchd's own log lines for this Label (why it did or did not start).") var launchd = false

    func run() throws {
        let (env, config) = try common.load()
        let s = try common.service(label, in: config)
        let ops = Ops(env: env)
        if launchd {
            print(ops.launchdLog(label: label, lines: lines))
            return
        }
        let paths = ops.logPaths(s)
        if paths.isEmpty { throw Failure("\(label) has no StandardOutPath/StandardErrorPath in config, so launchd discards its output") }
        if follow {
            let args = ["tail", "-n", String(lines), "-F"] + paths
            var cargs = args.map { strdup($0) } + [nil]
            execv("/usr/bin/tail", &cargs)
            throw Failure("cannot exec tail")
        }
        for path in paths {
            if paths.count > 1 { print(paint("--- \(env.abbreviate(path))", "2")) }
            print(Ops.tail(path, lines: lines))
        }
    }
}

struct Simulate: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Reload every enabled service of a domain, as launchd does at login or boot.",
        discussion: "Faithful for plist validity, permissions, RunAtLoad and the launchd environment. Not for cold-start conditions: network, volumes and Keychain are already available now."
    )
    enum Event: String, ExpressibleByArgument { case login, boot }
    @OptionGroup var common: Common
    @Argument(help: "login = user domain, boot = system domain (needs sudo).") var event: Event
    @Option(help: "Seconds to let jobs run before reporting.") var settle: Double = 3

    func run() throws {
        let (env, config) = try common.load()
        let domain: Domain = event == .login ? .user : .system
        if domain == .system && !env.isRoot { throw Failure("simulate boot needs root: sudo launchkit simulate boot") }
        if domain == .user && env.isRoot { throw Failure("simulate login must run as yourself, not root") }
        let pending = Planner.plan(reports: Inspector(env: env).reports(config), orphans: [], env: env, domains: [domain])
        if !pending.isEmpty { print(paint("note: \(pending.count) service(s) are out of sync with config; this simulates what is on disk now\n", "33")) }
        let rows = Ops(env: env).simulate(config, domain: domain, settle: settle, log: { print("  " + $0) })
        if rows.isEmpty { print("no enabled \(domain.rawValue)-domain services"); return }
        var out = [["LABEL", "LOADED", "RUNS", "EXIT", "RESULT"]]
        var failed = false
        for r in rows {
            let result: String
            if let e = r.error { result = paint("FAIL ", "31") + e.split(separator: "\n")[0]; failed = true }
            else if !r.loaded { result = paint("FAIL not loaded", "31"); failed = true }
            else if r.running { result = paint("running", "32") }
            else if r.runs == 0 { result = "loaded, not started (no RunAtLoad?)" }
            else if r.exitCode == 0 { result = paint("ok", "32") }
            else { result = paint("FAIL exit \(r.exitCode.map(String.init) ?? "?")", "31"); failed = true }
            out.append([r.label, r.loaded ? "yes" : "no", String(r.runs), r.exitCode.map(String.init) ?? "-", result])
        }
        print()
        table(out)
        if failed { throw ExitCode(1) }
    }
}

struct PlistCmd: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "plist", abstract: "Print the plist that config generates for a service, without writing it.")
    @OptionGroup var common: Common
    @Argument var label: String
    func run() throws {
        let (env, config) = try common.load()
        print(try PlistGenerator.generate(try common.service(label, in: config), env: env), terminator: "")
    }
}

struct Init: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Create an example config.yaml if there is none.")
    @OptionGroup var common: Common
    func run() throws {
        let env = common.env
        if FileManager.default.fileExists(atPath: env.configPath) { throw Failure("\(env.configPath) already exists") }
        try FileManager.default.createDirectory(atPath: (env.configPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Templates.config.write(toFile: env.configPath, atomically: true, encoding: .utf8)
        print("created \(env.configPath)")
    }
}

do {
    var command = try LaunchKit.parseAsRoot()
    try command.run()
} catch let e as Failure {
    FileHandle.standardError.write(Data("launchkit: \(e)\n".utf8))
    exit(1)
} catch let e as ConfigError {
    FileHandle.standardError.write(Data("launchkit: config: \(e)\n".utf8))
    exit(1)
} catch let e as SyncError {
    FileHandle.standardError.write(Data("launchkit: \(e)\n".utf8))
    exit(1)
} catch {
    LaunchKit.exit(withError: error)
}
