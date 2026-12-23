import Foundation
import LaunchKitCore
import SwiftUI

struct Row: Identifiable {
    let report: ServiceReport
    var id: String { report.label }
}

struct PlanPreview: Identifiable {
    let id = UUID()
    let title: String
    let userPlan: [PlanItem]
    let systemPlan: [PlanItem]
    let text: String
}

@MainActor
final class Model: ObservableObject {
    let env = Env.detect()
    @Published var config = Config()
    @Published var rows: [Row] = []
    /// Every launchd job, health-check jobs included: what sync plans from. `rows` is the same
    /// with each health check folded into its service, which is what the table shows.
    private var reports: [ServiceReport] = []
    @Published var orphans: [Orphan] = []
    @Published var configError: String?
    @Published var configMissing = false
    @Published var busy = false
    @Published var status = ""
    @Published var errorMessage: String?
    @Published var preview: PlanPreview?

    private var pendingRefresh = false

    /// The `launchkit` CLI shipped next to the app binary; used for the admin-prompt path.
    var cliPath: String {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("launchkit").path, fm.isExecutableFile(atPath: bundled),
           Bundle.main.bundlePath.hasSuffix(".app") {
            return bundled
        }
        // Unbundled (swift run): the CLI is built next to the app binary.
        return Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("launchkit").path ?? "launchkit"
    }

    func row(_ label: String?) -> Row? { rows.first { $0.id == label } }

    /// Services where launchd does not run what config.yaml says: the config was edited (by hand,
    /// in an editor) and not synced yet, or something changed the plist. The usual reason for
    /// "I fixed it in the config and it still fails".
    var outOfSync: [String] {
        guard configError == nil else { return [] }
        let labels = Planner.plan(reports: reports, orphans: orphans, env: env, adopt: false).map { item -> String in
            item.label.hasSuffix(Service.healthcheckSuffix) ? String(item.label.dropLast(Service.healthcheckSuffix.count)) : item.label
        }
        var seen = Set<String>()
        return labels.filter { seen.insert($0).inserted }
    }

    func refresh() {
        if busy { pendingRefresh = true; return }
        let env = self.env
        Task.detached {
            let result = Model.inspect(env)
            await MainActor.run { self.apply(result) }
        }
    }

    struct Snapshot {
        var config = Config()
        var rows: [Row] = []
        var reports: [ServiceReport] = []
        var orphans: [Orphan] = []
        var error: String?
        var missing = false
    }

    nonisolated static func inspect(_ env: Env) -> Snapshot {
        var snap = Snapshot()
        guard FileManager.default.fileExists(atPath: env.configPath) else {
            snap.missing = true
            return snap
        }
        do {
            let config = try Config.load(path: env.configPath).resolved(env)
            let inspector = Inspector(env: env)
            snap.config = config
            snap.reports = inspector.reports(config)
            snap.rows = Inspector.grouped(snap.reports).map(Row.init)
            snap.orphans = inspector.orphans(config)
            let failures = config.validate().filter { $0.level == .fail }
            if !failures.isEmpty { snap.error = failures.map(\.message).joined(separator: "\n") }
        } catch {
            snap.error = "\(error)"
        }
        return snap
    }

    private func apply(_ s: Snapshot) {
        configMissing = s.missing
        configError = s.error
        if s.error == nil || !s.rows.isEmpty || s.missing {
            config = s.config
            rows = s.rows
            reports = s.reports
            orphans = s.orphans
        }
    }

    /// Runs blocking work off the main thread, then refreshes the table.
    func perform(_ what: String, _ work: @escaping @Sendable (Env) throws -> String?) {
        guard !busy else { return }
        busy = true
        status = what + "…"
        let env = self.env
        Task.detached {
            let message: String?
            let failure: String?
            do { message = try work(env); failure = nil } catch { message = nil; failure = "\(error)" }
            let snap = Model.inspect(env)
            await MainActor.run {
                self.busy = false
                self.status = failure == nil ? (message ?? what + ": done") : what + ": failed"
                self.errorMessage = failure
                self.apply(snap)
                if self.pendingRefresh { self.pendingRefresh = false; self.refresh() }
            }
        }
    }

    // MARK: sync

    func previewSync(only: Set<String>? = nil) {
        guard configError == nil else { errorMessage = configError; return }
        let user = Planner.plan(reports: reports, orphans: orphans, env: env, domains: [.user], only: only)
        let system = Planner.plan(reports: reports, orphans: orphans, env: env, domains: [.system], only: only)
        if user.isEmpty && system.isEmpty {
            status = "Everything is in sync"
            return
        }
        var text = ""
        for item in user + system {
            text += "\(item.label)  [\(item.domain.rawValue)]\n"
            for a in item.actions { text += "   • \(a.describe(env))\n" }
        }
        if !system.isEmpty { text += "\nSystem-domain changes ask for an administrator password." }
        preview = PlanPreview(title: only == nil ? "Sync with config" : "Sync \(only!.sorted().joined(separator: ", "))",
                              userPlan: user, systemPlan: system, text: text)
    }

    func applySync(_ p: PlanPreview) {
        let config = self.config
        let cli = cliPath
        let labels = p.systemPlan.map(\.label).filter { config.service($0) != nil }
        let orphanOnly = p.systemPlan.contains { config.service($0.label) == nil }
        perform("Sync") { env in
            try Executor(env: env).execute(p.userPlan, config: config)
            if !p.systemPlan.isEmpty {
                try Model.elevate(cli: cli, env: env, args: ["sync", "--system", "--yes"] + (orphanOnly ? [] : labels))
            }
            return "Synced \(p.userPlan.count + p.systemPlan.count) service(s)"
        }
    }

    nonisolated static func elevate(cli: String, env: Env, args: [String]) throws {
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = ([cli] + args + ["--home", env.home, "--config", env.configPath]).map(quote).joined(separator: " ")
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped) 2>&1\" with prompt \"LaunchKit wants to change system launch daemons.\" with administrator privileges"
        let r = Shell.run("/usr/bin/osascript", ["-e", script])
        if !r.ok { throw SyncError(message: r.message) }
    }

    // MARK: edits (config first, then launchd)

    func setEnabled(_ label: String, _ enabled: Bool) {
        guard let i = config.services.firstIndex(where: { $0.label == label }), config.services[i].enabled != enabled else { return }
        if let parent = config.services[i].derivedFrom {
            errorMessage = "\(label) is generated from the healthcheck of \(parent). Switch \(parent) instead, or remove its `healthcheck:` key."
            return
        }
        var next = config
        next.services[i].enabled = enabled
        commit(next, what: enabled ? "Enable \(label)" : "Disable \(label)", syncLabel: label)
    }

    func remove(_ label: String) {
        if let parent = config.service(label)?.derivedFrom {
            errorMessage = "\(label) is generated. Remove the `healthcheck:` key from \(parent) instead."
            return
        }
        var next = config
        next.services.removeAll { $0.label == label }
        commit(next, what: "Remove \(label)", syncLabel: nil)
    }

    /// Returns an error text when the YAML cannot be accepted.
    func saveService(yaml: String, replacing original: String?) -> String? {
        do {
            return saveService(try Config.parseService(yaml: yaml), replacing: original)
        } catch {
            return "\(error)"
        }
    }

    /// Labels of the services defined in config, without the one being edited.
    func otherLabels(than original: String?) -> Set<String> {
        Set(config.services.filter { $0.label != original }.map(\.label))
    }

    func saveService(_ s: Service, replacing original: String?) -> String? {
        let failures = s.validate().filter { $0.level == .fail }
        if !failures.isEmpty { return failures.map(\.message).joined(separator: "\n") }
        var next = config
        if let original, let i = next.services.firstIndex(where: { $0.label == original }) {
            next.services[i] = s
        } else {
            next.services.append(s)
        }
        let dup = next.resolved(env).validate().filter { $0.level == .fail }
        if !dup.isEmpty { return dup.map(\.message).joined(separator: "\n") }
        // Everything is synced: a renamed Label or a removed healthcheck leaves an orphan plist behind.
        commit(next, what: "Save \(s.label)", syncLabel: nil)
        return nil
    }

    private func commit(_ edited: Config, what: String, syncLabel: String?) {
        let cli = cliPath
        perform(what) { env in
            try edited.save(path: env.configPath)
            let next = edited.resolved(env)
            let inspector = Inspector(env: env)
            let reports = inspector.reports(next)
            let orphans = inspector.orphans(next)
            let only = syncLabel.map { Set([$0, $0 + Service.healthcheckSuffix]) }
            try Executor(env: env).execute(Planner.plan(reports: reports, orphans: orphans, env: env, domains: [.user], only: only, adopt: false), config: next)
            let system = Planner.plan(reports: reports, orphans: orphans, env: env, domains: [.system], only: only, adopt: false)
            if !system.isEmpty {
                try Model.elevate(cli: cli, env: env, args: ["sync", "--system", "--yes"] + (syncLabel.map { [$0] } ?? []))
            }
            return nil
        }
    }

    func createConfig() {
        perform("Create config") { env in
            try FileManager.default.createDirectory(atPath: (env.configPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Templates.config.write(toFile: env.configPath, atomically: true, encoding: .utf8)
            return "Created \(env.abbreviate(env.configPath))"
        }
    }

    // MARK: run / simulate

    enum Control: String { case start, stop, restart }

    func control(_ c: Control, _ label: String) {
        guard let s = config.service(label) else { return }
        let cli = cliPath
        perform("\(c.rawValue.capitalized) \(label)") { env in
            if s.domain == .system {
                try Model.elevate(cli: cli, env: env, args: [c.rawValue, label])
                return "\(label): \(c.rawValue) done"
            }
            let ops = Ops(env: env)
            switch c {
            case .stop:
                try ops.stop(s)
                return "\(label): stopped until Start, Sync or next login"
            case .start, .restart:
                let r = c == .start ? try ops.start(s) : try ops.restart(s)
                if r.failed { throw SyncError(message: "\(label) \(r.summary)") }
                return "\(label): \(r.summary)"
            }
        }
    }

    // MARK: files

    /// Files are opened in the scope of a service, with its open command (else the default app).
    func open(_ path: String, label: String?) {
        // the copies first: a closure must not use the local `config` before it is declared
        // (the compiler of the release pipeline refuses that, a newer one silently took self.config)
        let env = self.env, config = self.config
        let s = label.flatMap { config.service($0) }
        Task.detached {
            do { try Ops(env: env).open(path, service: s, config: config) } catch {
                let text = "\(error)"
                await MainActor.run { self.errorMessage = text }
            }
        }
    }

    func reveal(_ path: String) {
        do { try Ops(env: env).reveal(path) } catch { errorMessage = "\(error)" }
    }

    func simulateLogin() {
        let config = self.config
        perform("Simulate login") { env in
            let rows = Ops(env: env).simulate(config, domain: .user)
            let bad = rows.filter { $0.error != nil || !$0.loaded || ($0.runs > 0 && !$0.running && $0.exitCode != 0) }
            if !bad.isEmpty {
                throw SyncError(message: "Failed after reload:\n" + bad.map { "\($0.label): \($0.error ?? ($0.loaded ? "exit code \($0.exitCode.map(String.init) ?? "?")" : "not loaded"))" }.joined(separator: "\n"))
            }
            return "Simulated login: \(rows.count) service(s) reloaded, all fine"
        }
    }
}
