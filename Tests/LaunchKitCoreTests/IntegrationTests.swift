import XCTest
@testable import LaunchKitCore

/// Drives the real launchd (your gui domain) with a throwaway job whose plist lives in a temp
/// directory. Nothing is written to ~/Library/LaunchAgents. Skip with LAUNCHKIT_SKIP_INTEGRATION=1.
final class IntegrationTests: XCTestCase {
    let label = "launchkit-test.integration"
    var dir = ""
    var env: Env!
    let client = SystemLaunchctl()

    override func setUpWithError() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["LAUNCHKIT_SKIP_INTEGRATION"] != nil)
        try XCTSkipIf(geteuid() == 0, "run as a normal user")
        // launchd resolves paths itself, so avoid the /var -> /private/var symlink.
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path + "/lk-int-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir + "/agents", withIntermediateDirectories: true)
        env = Env(home: dir, configPath: dir + "/config.yaml", agentsDir: dir + "/agents", daemonsDir: dir + "/daemons",
                  backupsDir: dir + "/backups", uid: getuid(), isRoot: false)
        cleanup()
    }

    override func tearDown() {
        guard env != nil else { return }
        cleanup()
        try? FileManager.default.removeItem(atPath: dir)
    }

    func cleanup() {
        for l in [label, label + ".healthcheck"] {
            let target = env.serviceTarget(.user, l)
            Executor(env: env, client: client).bootout([target])
            _ = client.launchctl(["enable", target])
        }
    }

    func config(exit code: Int = 0, enabled: Bool = true) throws -> Config {
        try "echo \"ran with PATH=$PATH\" >> \"$1\"; echo to-stdout; exit $2\n".write(toFile: dir + "/job.sh", atomically: true, encoding: .utf8)
        return try Config.parse("""
        version: 1
        services:
          - domain: user
            enabled: \(enabled)
            Label: \(label)
            ProgramArguments:
              - /bin/sh
              - ~/job.sh
              - ~/marker.txt
              - "\(code)"
            RunAtLoad: true
            StandardOutPath: ~/out.log
            StandardErrorPath: ~/out.log
        """)
    }

    @discardableResult
    func sync(_ config: Config) throws -> [PlanItem] {
        let inspector = Inspector(env: env, client: client)
        let plan = Planner.plan(reports: inspector.reports(config), orphans: inspector.orphans(config), env: env, domains: [.user])
        try Executor(env: env, client: client).execute(plan, config: config)
        return plan
    }

    func report(_ config: Config) -> ServiceReport {
        Inspector(env: env, client: client).reports(config)[0]
    }

    func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if condition() { return }; usleep(100_000) }
        XCTFail("timed out waiting for: \(what)")
    }

    func testFullLifecycleAgainstRealLaunchd() throws {
        let target = env.serviceTarget(.user, label)
        var cfg = try config()

        // 1. first sync: plist generated with expanded paths, loaded, RunAtLoad fires
        XCTAssertEqual(report(cfg).sync, .missing)
        try sync(cfg)
        let plistPath = dir + "/agents/\(label).plist"
        let xml = try String(contentsOfFile: plistPath, encoding: .utf8)
        XCTAssertTrue(xml.contains("\(dir)/out.log") && xml.contains("\(dir)/job.sh") && xml.contains("\(dir)/marker.txt"))
        XCTAssertFalse(xml.replacingOccurrences(of: "~/config.yaml", with: "").contains("~/"))
        waitUntil("RunAtLoad run") { (self.client.state(target).runs ?? 0) >= 1 && !self.client.state(target).running }
        let marker = try String(contentsOfFile: dir + "/marker.txt", encoding: .utf8)
        XCTAssertTrue(marker.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), "job should see launchd's minimal PATH, got: \(marker)")
        XCTAssertEqual(Ops.tail(dir + "/out.log").trimmingCharacters(in: .whitespacesAndNewlines), "to-stdout")

        // 2. everything green, nothing left to do
        var r = report(cfg)
        XCTAssertEqual(r.sync, .inSync)
        XCTAssertTrue(r.marked && r.permissionsOK && r.loadedMatchesFile && r.job.loaded)
        XCTAssertEqual(r.job.lastExit, 0)
        XCTAssertLessThanOrEqual(r.level, .info, "\(r.checks)")
        XCTAssertEqual(try sync(cfg), [])

        // 3. run now through launchd
        let run = try Ops(env: env, client: client).runNow(cfg.services[0], timeout: 30)
        XCTAssertFalse(run.timedOut)
        XCTAssertEqual(run.exitCode, 0)
        XCTAssertEqual(try String(contentsOfFile: dir + "/marker.txt", encoding: .utf8).split(separator: "\n").count, 2)

        // 4. config changes -> differs -> sync reloads -> launchd runs the new definition
        cfg = try config(exit: 3)
        r = report(cfg)
        guard case .differs(let d) = r.sync else { return XCTFail("expected differs, got \(r.sync)") }
        XCTAssertTrue(d[0].hasPrefix("ProgramArguments:"))
        try sync(cfg)
        waitUntil("failing run") { self.client.state(target).lastExit == 3 }
        XCTAssertTrue(report(cfg).checks.contains { $0.name == "state" && $0.level == .warn && $0.message.contains("exit code 3") })

        // 5. hand-edited permissions are detected and repaired
        chmod(plistPath, 0o666)
        XCTAssertFalse(report(cfg).permissionsOK)
        try sync(cfg)
        XCTAssertTrue(report(cfg).permissionsOK)

        // 6. simulate login reloads the job and reports its result
        let rows = Ops(env: env, client: client).simulate(cfg, domain: .user, settle: 2)
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].loaded)
        XCTAssertEqual(rows[0].exitCode, 3)
        XCTAssertNil(rows[0].error)

        // 7. disable: unloaded and marked disabled in launchd; enable brings it back
        cfg = try config(exit: 3, enabled: false)
        try sync(cfg)
        r = report(cfg)
        XCTAssertFalse(r.job.loaded)
        XCTAssertTrue(r.disabled)
        XCTAssertEqual(try sync(cfg), [])
        cfg = try config(exit: 3, enabled: true)
        try sync(cfg)
        r = report(cfg)
        XCTAssertTrue(r.job.loaded)
        XCTAssertFalse(r.disabled)

        // 8. removed from config -> orphan -> unloaded and deleted
        let empty = Config()
        XCTAssertEqual(Inspector(env: env, client: client).orphans(empty).map(\.label), [label])
        try Executor(env: env, client: client).execute(
            Planner.plan(reports: [], orphans: Inspector(env: env, client: client).orphans(empty), env: env), config: empty)
        XCTAssertFalse(client.state(target).loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plistPath))
    }

    /// A kept-alive process: launchd restarts it when killed, Stop really stops it, and the
    /// generated health-check job restarts it when the check fails although the process is alive.
    func testServerRestartPolicyStopStartAndHealthcheck() throws {
        let target = env.serviceTarget(.user, label)
        FileManager.default.createFile(atPath: dir + "/healthy", contents: nil)
        let cfg = try Config.parse("""
        services:
          - Label: \(label)
            ProgramArguments: [/bin/sleep, "600"]
            KeepAlive: true
            ThrottleInterval: 1
            StandardErrorPath: ~/server.log
            healthcheck:
              command: test -f ~/healthy
              interval: 5
              retries: 1
        """).resolved(env)
        XCTAssertEqual(cfg.services.count, 2)
        try sync(cfg)
        let ops = Ops(env: env, client: client)
        let server = cfg.services[0]
        waitUntil("server up") { self.client.state(target).running }
        let pid1 = try XCTUnwrap(client.state(target).pid)
        XCTAssertTrue(try ops.start(server).alreadyRunning)

        // restart policy: killed -> launchd brings it back with a new pid
        kill(pid_t(pid1), SIGKILL)
        waitUntil("launchd restarts the killed server") { self.client.state(target).running && self.client.state(target).pid != pid1 }

        // stop: stays down despite KeepAlive; reported as stopped, not as broken
        try ops.stop(server)
        sleep(3)
        XCTAssertFalse(client.state(target).loaded)
        let stopped = Inspector(env: env, client: client).reports(cfg)[0]
        XCTAssertEqual(stopped.stateSummary, "stopped")
        XCTAssertFalse(stopped.checks.contains { $0.name == "state" && $0.level == .fail })

        // start again, then restart gives a new pid
        let started = try ops.start(server)
        XCTAssertTrue(started.running, started.summary)
        let pid2 = try XCTUnwrap(started.pid)
        let restarted = try ops.restart(server)
        XCTAssertTrue(restarted.running, restarted.summary)
        let pid3 = try XCTUnwrap(restarted.pid)
        XCTAssertNotEqual(pid2, pid3)

        // healthy so far: the health-check job must not have touched it
        let hcTarget = env.serviceTarget(.user, label + ".healthcheck")
        waitUntil("first health check") { (self.client.state(hcTarget).runs ?? 0) >= 1 }
        XCTAssertEqual(client.state(target).pid, pid3)

        // unhealthy while the process is alive -> restarted by the health check, logged in the server's log
        try FileManager.default.removeItem(atPath: dir + "/healthy")
        waitUntil("health check restarts the hung server", timeout: 30) { self.client.state(target).running && self.client.state(target).pid != pid3 }
        waitUntil("restart logged") { ((try? String(contentsOfFile: self.dir + "/server.log", encoding: .utf8)) ?? "").contains("healthcheck failed 1x, restarting \(self.label)") }
        let hc = Inspector(env: env, client: client).reports(cfg)[1]
        XCTAssertTrue(hc.checks.contains { $0.name == "state" && $0.message.contains("FAILED") }, "\(hc.checks)")
    }
}
