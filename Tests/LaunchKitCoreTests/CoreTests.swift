import XCTest
@testable import LaunchKitCore

let sshYaml = """
version: 1
services:
  - domain: user
    enabled: true
    description: |
      Adds key to ssh-agent.
      Uses --apple-use-keychain once.
    Label: com.szdz.ssh-add-gits-encryption
    ProgramArguments:
      - /bin/bash
      - ~/.ssh/ssh-add-gits-encryption.sh
    RunAtLoad: true
    StartOnMount: true
    StandardOutPath: ~/Library/Logs/ssh-add-gits-encryption.log
    StandardErrorPath: ~/Library/Logs/ssh-add-gits-encryption.log
"""

func testEnv(_ dir: String = "/tmp/lk", home: String = "/Users/szdz") -> Env {
    Env(home: home, configPath: home + "/.launchkit/config.yaml", agentsDir: dir + "/agents", daemonsDir: dir + "/daemons",
        backupsDir: dir + "/backups", uid: getuid(), isRoot: false)
}

final class FakeLaunchctl: LaunchctlClient {
    var loaded: [String: String] = [:]   // target -> print output
    var disabled = ""
    var calls: [[String]] = []
    func launchctl(_ args: [String]) -> CmdResult {
        calls.append(args)
        switch args[0] {
        case "print": return loaded[args[1]].map { CmdResult(status: 0, out: $0) } ?? CmdResult(status: 113, err: "Could not find service")
        case "print-disabled": return CmdResult(status: 0, out: disabled)
        default: return CmdResult(status: 0)
        }
    }
}

final class ConfigTests: XCTestCase {
    func testParseSeparatesLaunchKitKeysFromPlistKeys() throws {
        let c = try Config.parse(sshYaml)
        XCTAssertEqual(c.services.count, 1)
        let s = c.services[0]
        XCTAssertEqual(s.domain, .user)
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.label, "com.szdz.ssh-add-gits-encryption")
        XCTAssertEqual(s.plist.map(\.key), ["Label", "ProgramArguments", "RunAtLoad", "StartOnMount", "StandardOutPath", "StandardErrorPath"])
        XCTAssertEqual(s["RunAtLoad"], .bool(true))
        XCTAssertEqual(s.validate().filter { $0.level >= .warn }, [])
    }

    func testTildeExpansionEverywhere() throws {
        let s = try Config.parseService(yaml: """
        Label: a.b
        ProgramArguments: [~/bin/x, --out, ~/out, "~", not~/touched, /abs]
        EnvironmentVariables: { A: ~/a, B: plain }
        WatchPaths: [~/w]
        """)
        let d = s.expandedPlist(home: "/Users/me")
        XCTAssertEqual(d["ProgramArguments"] as? [String], ["/Users/me/bin/x", "--out", "/Users/me/out", "/Users/me", "not~/touched", "/abs"])
        XCTAssertEqual(d["EnvironmentVariables"] as? [String: String], ["A": "/Users/me/a", "B": "plain"])
        XCTAssertEqual(d["WatchPaths"] as? [String], ["/Users/me/w"])
    }

    func testScalarTyping() throws {
        let s = try Config.parseService(yaml: """
        Label: "123"
        Program: /bin/true
        StartInterval: 300
        RunAtLoad: false
        EnvironmentVariables: { N: "5", T: "true" }
        """)
        XCTAssertEqual(s["Label"], .string("123"))
        XCTAssertEqual(s["StartInterval"], .int(300))
        XCTAssertEqual(s["RunAtLoad"], .bool(false))
        XCTAssertEqual(s.validate().filter { $0.level == .fail }, [])
    }

    func testYamlRoundTripKeepsOrderTypesAndAmbiguousStrings() throws {
        var c = try Config.parse(sshYaml)
        c.services.append(try Config.parseService(yaml: """
        domain: system
        enabled: false
        Label: x.y
        Program: /bin/true
        StartInterval: 60
        KeepAlive: { SuccessfulExit: false }
        EnvironmentVariables: { N: "5", T: "true", E: "", H: "~" }
        """))
        let again = try Config.parse(try c.yaml())
        XCTAssertEqual(again, c)
    }

    func testErrors() {
        XCTAssertThrowsError(try Config.parse("version: 2\nservices: []"))
        XCTAssertThrowsError(try Config.parse("services:\n  - label: lower\n")) { e in
            XCTAssertTrue("\(e)".contains("unknown key `label`"))
        }
        XCTAssertThrowsError(try Config.parse("services:\n  - domain: root\n    Label: a\n"))
        XCTAssertThrowsError(try Config.parse("bogus: 1"))
    }

    func testValidation() throws {
        let s = try Config.parseService(yaml: "RunAtLoad: yes\nProgramArguments: /bin/x\nFancyNewKey: 1")
        let msgs = s.validate()
        XCTAssertTrue(msgs.contains(Issue(.fail, "Label is required")))
        XCTAssertTrue(msgs.contains { $0.level == .fail && $0.message.hasPrefix("RunAtLoad must be true or false") })
        XCTAssertTrue(msgs.contains { $0.level == .fail && $0.message.hasPrefix("ProgramArguments must be a list of strings") })
        XCTAssertTrue(msgs.contains { $0.level == .info && $0.message.hasPrefix("FancyNewKey") })

        let dup = try Config.parse("services:\n  - {Label: a, Program: /bin/true}\n  - {Label: a, Program: /bin/true}")
        XCTAssertEqual(dup.validate().count, 1)
    }
}

final class PlistTests: XCTestCase {
    /// The generated plist must equal the hand-written one this project started from.
    func testGeneratesTheOriginalHandWrittenPlist() throws {
        let s = try Config.parse(sshYaml).services[0]
        let xml = try PlistGenerator.generate(s, env: testEnv())
        let parsed = try PropertyListSerialization.propertyList(from: Data(xml.utf8), options: [], format: nil) as! NSDictionary
        let original: NSDictionary = [
            "Label": "com.szdz.ssh-add-gits-encryption",
            "ProgramArguments": ["/bin/bash", "/Users/szdz/.ssh/ssh-add-gits-encryption.sh"],
            "RunAtLoad": true,
            "StartOnMount": true,
            "StandardOutPath": "/Users/szdz/Library/Logs/ssh-add-gits-encryption.log",
            "StandardErrorPath": "/Users/szdz/Library/Logs/ssh-add-gits-encryption.log",
        ]
        XCTAssertEqual(parsed, original)
        XCTAssertTrue(xml.contains(PlistGenerator.marker))
        XCTAssertTrue(xml.contains("~/.launchkit/config.yaml"))
        XCTAssertTrue(xml.contains("Uses - -apple-use-keychain once."), "double dash must be defused inside an XML comment")
        XCTAssertFalse(xml.contains("~/.ssh"))
    }

    func testDiff() throws {
        let s = try Config.parse(sshYaml).services[0]
        let expected = s.expandedPlist(home: "/Users/szdz")
        XCTAssertEqual(PlistGenerator.diff(expected: expected, actual: expected as NSDictionary), [])
        var changed = expected
        changed["RunAtLoad"] = false
        changed["Extra"] = "x"
        changed.removeValue(forKey: "StartOnMount")
        let d = PlistGenerator.diff(expected: expected, actual: changed as NSDictionary)
        XCTAssertEqual(d, [
            "Extra: only in plist (\"x\")",
            "RunAtLoad: config true ≠ plist false",
            "StartOnMount: missing in plist (config: true)",
        ])
    }
}

final class LaunchctlParsingTests: XCTestCase {
    func testParsePrint() {
        let out = """
        gui/503/com.x = {
        \tactive count = 0
        \tpath = /Users/szdz/Library/LaunchAgents/com.x.plist
        \tstate = not running

        \tprogram = /bin/bash
        \targuments = {
        \t\t/bin/bash
        \t\t/Users/szdz/a b.sh
        \t}

        \tstdout path = /tmp/o.log
        \tstderr path = /tmp/e.log
        \truns = 72
        \tlast exit code = 0
        \tresource coalition = {
        \t\tstate = active
        \t}
        }
        """
        let s = JobState.parse(out)
        XCTAssertTrue(s.loaded)
        XCTAssertFalse(s.running)
        XCTAssertEqual(s.arguments, ["/bin/bash", "/Users/szdz/a b.sh"])
        XCTAssertEqual(s.runs, 72)
        XCTAssertEqual(s.lastExit, 0)
        XCTAssertEqual(s.stdoutPath, "/tmp/o.log")
        XCTAssertEqual(s.stderrPath, "/tmp/e.log")

        let never = JobState.parse("x = {\n\tstate = running\n\tpid = 41\n\truns = 1\n\tlast exit code = (never exited)\n}")
        XCTAssertTrue(never.running)
        XCTAssertEqual(never.pid, 41)
        XCTAssertNil(never.lastExit)
    }

    func testParseDisabled() {
        let out = "disabled services = {\n\t\"a.b\" => disabled\n\t\"c.d\" => enabled\n\t\"old\" => true\n\t\"old2\" => false\n}\n"
        XCTAssertEqual(parseDisabled(out), ["a.b", "old"])
    }
}

final class PlannerTests: XCTestCase {
    var dir = ""
    var env: Env!
    let fake = FakeLaunchctl()

    override func setUp() {
        dir = NSTemporaryDirectory() + "lk-plan-" + UUID().uuidString
        try! FileManager.default.createDirectory(atPath: dir + "/agents", withIntermediateDirectories: true)
        env = testEnv(dir, home: dir)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    func service(enabled: Bool = true) -> Service {
        Service(enabled: enabled, plist: [
            .init("Label", .string("t.one")),
            .init("ProgramArguments", .array([.string("/bin/sh"), .string("-c"), .string("true")])),
        ])
    }

    func plan(_ config: Config) -> [PlanItem] {
        let i = Inspector(env: env, client: fake)
        return Planner.plan(reports: i.reports(config), orphans: i.orphans(config), env: env)
    }

    func printOutput(_ args: [String]) -> String {
        "x = {\n\tstate = not running\n\targuments = {\n" + args.map { "\t\t\($0)\n" }.joined() + "\t}\n\truns = 1\n\tlast exit code = 0\n}"
    }

    func testNewServiceIsWrittenAndLoaded() {
        let p = plan(Config(services: [service()]))
        XCTAssertEqual(p.map(\.actions), [[.write(label: "t.one"), .bootstrap(domainTarget: env.domainTarget(.user), path: dir + "/agents/t.one.plist")]])
    }

    func testInSyncAndLoadedNeedsNothing() throws {
        let s = service()
        try PlistGenerator.generate(s, env: env).write(toFile: env.plistPath(s), atomically: true, encoding: .utf8)
        chmod(env.plistPath(s), 0o644)
        fake.loaded[env.serviceTarget(.user, "t.one")] = printOutput(["/bin/sh", "-c", "true"])
        XCTAssertEqual(plan(Config(services: [s])), [])
    }

    func testChangedConfigReloads() throws {
        let s = service()
        let path = env.plistPath(s)
        try PlistGenerator.generate(s, env: env).write(toFile: path, atomically: true, encoding: .utf8)
        let target = env.serviceTarget(.user, "t.one")
        fake.loaded[target] = printOutput(["/bin/sh", "-c", "true"])
        var changed = s
        changed.plist.append(.init("RunAtLoad", .bool(true)))
        XCTAssertEqual(plan(Config(services: [changed])).first?.actions,
                       [.write(label: "t.one"), .bootout(target: target), .bootstrap(domainTarget: env.domainTarget(.user), path: path)])
    }

    func testStaleLoadedDefinitionReloadsWithoutRewriting() throws {
        let s = service()
        let path = env.plistPath(s)
        try PlistGenerator.generate(s, env: env).write(toFile: path, atomically: true, encoding: .utf8)
        let target = env.serviceTarget(.user, "t.one")
        fake.loaded[target] = printOutput(["/bin/sh", "-c", "false"])
        XCTAssertEqual(plan(Config(services: [s])).first?.actions,
                       [.bootout(target: target), .bootstrap(domainTarget: env.domainTarget(.user), path: path)])
    }

    func testBadPermissionsAreFixedAndReloaded() throws {
        let s = service()
        let path = env.plistPath(s)
        try PlistGenerator.generate(s, env: env).write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o666)
        let p = plan(Config(services: [s]))
        XCTAssertEqual(p.first?.actions, [.fixPermissions(path: path, domain: .user), .bootstrap(domainTarget: env.domainTarget(.user), path: path)])
    }

    func testDisabledServiceIsUnloadedAndDisabled() throws {
        let s = service(enabled: false)
        let path = env.plistPath(s)
        try PlistGenerator.generate(s, env: env).write(toFile: path, atomically: true, encoding: .utf8)
        let target = env.serviceTarget(.user, "t.one")
        fake.loaded[target] = printOutput(["/bin/sh", "-c", "true"])
        XCTAssertEqual(plan(Config(services: [s])).first?.actions, [.bootout(target: target), .disable(target: target)])
        fake.loaded = [:]
        fake.disabled = "\t\"t.one\" => disabled\n"
        XCTAssertEqual(plan(Config(services: [s])), [])
        // and back on
        XCTAssertEqual(plan(Config(services: [service()])).first?.actions,
                       [.enable(target: target), .bootstrap(domainTarget: env.domainTarget(.user), path: path)])
    }

    func testUnmarkedPlistIsBackedUpBeforeAdoption() throws {
        let s = service()
        let path = env.plistPath(s)
        let data = try PropertyListSerialization.data(fromPropertyList: s.expandedPlist(home: env.home), format: .xml, options: 0)
        FileManager.default.createFile(atPath: path, contents: data)
        fake.loaded[env.serviceTarget(.user, "t.one")] = printOutput(["/bin/sh", "-c", "true"])
        // identical content: adopt without reloading
        XCTAssertEqual(plan(Config(services: [s])).first?.actions, [.backup(path: path), .write(label: "t.one")])
        // ...but only when asked to: saving another service must not rewrite a hand-written plist
        let i = Inspector(env: env, client: fake)
        let config = Config(services: [s])
        XCTAssertEqual(Planner.plan(reports: i.reports(config), orphans: [], env: env, adopt: false), [])
    }

    func testOrphansAreRemovedButForeignPlistsAreNeverTouched() throws {
        let s = service()
        try PlistGenerator.generate(s, env: env).write(toFile: env.plistPath(s), atomically: true, encoding: .utf8)
        let foreign = dir + "/agents/com.dropbox.agent.plist"
        let data = try PropertyListSerialization.data(fromPropertyList: ["Label": "com.dropbox.agent"], format: .xml, options: 0)
        FileManager.default.createFile(atPath: foreign, contents: data)
        let target = env.serviceTarget(.user, "t.one")
        fake.loaded[target] = printOutput(["/bin/sh", "-c", "true"])
        let p = plan(Config(services: []))
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p[0].actions, [.bootout(target: target), .remove(path: env.plistPath(s))])
    }

    func testInvalidServiceIsNeverActedOn() {
        let bad = Service(plist: [.init("Label", .string("t.bad")), .init("RunAtLoad", .string("yes"))])
        XCTAssertEqual(plan(Config(services: [bad])), [])
    }

    func testSystemDomainChecksRootSafety() throws {
        let script = dir + "/s.sh"
        FileManager.default.createFile(atPath: script, contents: Data("#!/bin/sh\n".utf8))
        let s = Service(domain: .system, plist: [.init("Label", .string("t.sys")), .init("ProgramArguments", .array([.string("/bin/sh"), .string(script)]))])
        let r = Inspector(env: env, client: fake).report(s, disabled: [])
        XCTAssertTrue(r.checks.contains { $0.name == "root safety" && $0.level == .fail && $0.message.contains(script) })
        XCTAssertFalse(r.checks.contains { $0.name == "root safety" && $0.level == .fail && $0.message.hasPrefix("/bin/sh:") })
    }

    func testPrivacyWarning() {
        let s = Service(plist: [.init("Label", .string("t.p")), .init("ProgramArguments", .array([.string("/bin/sh"), .string("~/Documents/x.sh")]))])
        let r = Inspector(env: env, client: fake).report(s, disabled: [])
        XCTAssertTrue(r.checks.contains { $0.name == "privacy" && $0.level == .warn })
    }
}

final class ServerFeatureTests: XCTestCase {
    let yaml = """
    version: 1
    open_command: code --goto "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN"
    services:
      - domain: user
        enabled: true
        open_command: |
          "/Apps/Visual Studio Code.app/bin/code" \\
            --goto "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN"
        healthcheck:
          command: curl -fsS --max-time 5 http://localhost:3000/health
          interval: 20
        Label: com.me.api
        ProgramArguments: [/usr/local/bin/node, ~/srv/api/server.js]
        WorkingDirectory: ~/srv/api
        KeepAlive: true
        StandardOutPath: ~/Library/Logs/api.log
        StandardErrorPath: ~/Library/Logs/api.err.log
      - Label: com.me.once
        Program: /bin/true
        KeepAlive: { SuccessfulExit: false }
        ThrottleInterval: 30
    """

    func testOpenCommandAndHealthcheckParseAndRoundTrip() throws {
        let c = try Config.parse(yaml)
        let api = c.services[0]
        XCTAssertEqual(api.healthcheck, Healthcheck(command: "curl -fsS --max-time 5 http://localhost:3000/health", interval: 20, retries: 3))
        XCTAssertTrue(api.openCommand!.hasPrefix("\"/Apps/Visual Studio Code.app"))
        XCTAssertNil(c.services[1].openCommand, "the old global open_command is accepted and ignored")
        XCTAssertFalse(try c.yaml().hasPrefix("version: 1\nopen_command"), "and not written back")
        XCTAssertEqual(try Config.parse(try c.yaml()), c)
        XCTAssertNil(api.expandedPlist(home: "/h")["healthcheck"], "LaunchKit keys never leak into the plist")
        XCTAssertThrowsError(try Config.parseService(yaml: "Label: a\nhealthcheck: {cmd: x}"))
    }

    func testRestartPolicy() throws {
        let c = try Config.parse(yaml)
        XCTAssertTrue(c.services[0].isLongRunning)
        XCTAssertEqual(c.services[0].restartPolicy, "always restarted when it exits, at most once per 10 s (default ThrottleInterval)")
        XCTAssertEqual(c.services[1].restartPolicy, "restarted when it exits with an error (not after a clean exit 0), at most once per 30 s")
        let once = try Config.parseService(yaml: "Label: a\nProgram: /bin/true\nRunAtLoad: true")
        XCTAssertFalse(once.isLongRunning)
        XCTAssertTrue(once.restartPolicy.hasPrefix("never restarted"))
    }

    func testHealthcheckBecomesACompanionJobThatIsNeverSaved() throws {
        let env = testEnv()
        let c = try Config.parse(yaml).resolved(env)
        XCTAssertEqual(c.services.map(\.label), ["com.me.api", "com.me.api.healthcheck", "com.me.once"])
        XCTAssertEqual(c.resolved(env), c, "resolving twice changes nothing")
        let h = c.services[1]
        XCTAssertEqual(h.derivedFrom, "com.me.api")
        XCTAssertEqual(h["StartInterval"], .int(20))
        XCTAssertEqual(h["StandardOutPath"], .string("~/Library/Logs/api.err.log"))
        let script = h["ProgramArguments"]!.stringArray![2]
        XCTAssertTrue(script.contains("( curl -fsS --max-time 5 http://localhost:3000/health )"))
        XCTAssertTrue(script.contains("/bin/launchctl kickstart -k gui/\(getuid())/com.me.api"))
        XCTAssertEqual(h.validate().filter { $0.level >= .warn }, [])
        XCTAssertFalse(try c.yaml().contains("com.me.api.healthcheck"))
        XCTAssertEqual(try Config.parse(try c.yaml()), try Config.parse(yaml))
    }

    func testFilesAndOpenCommandReceivesPathLineAndColumn() throws {
        let dir = NSTemporaryDirectory() + "lk-open-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var env = testEnv(dir, home: dir)
        env.configPath = dir + "/config.yaml"
        let text = """
        services:
          - Label: other
            Program: /bin/true
          - Label: t.files
            open_command: printf '%s' "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN:$LABEL" > "$HOME/opened.txt"
            ProgramArguments: [/bin/sh, ~/run.sh]
            WorkingDirectory: ~/
            StandardOutPath: ~/a b.log
            StandardErrorPath: ~/a b.log
        """
        try text.write(toFile: env.configPath, atomically: true, encoding: .utf8)
        let config = try Config.load(path: env.configPath)
        let s = config.services[1]
        let ops = Ops(env: env, client: FakeLaunchctl())
        XCTAssertEqual(ops.files(s).map(\.title), ["config", "plist", "log", "script", "working directory"])
        XCTAssertEqual(ops.files(s)[2].path, dir + "/a b.log")

        try "one\ntwo\nthree\n".write(toFile: dir + "/a b.log", atomically: true, encoding: .utf8)
        try ops.open(dir + "/a b.log", service: s, config: config)
        XCTAssertEqual(try String(contentsOfFile: dir + "/opened.txt", encoding: .utf8), "\(dir)/a b.log:3:1:t.files", "logs open at their last line")

        try ops.open(env.configPath, service: s, config: config)
        XCTAssertEqual(try String(contentsOfFile: dir + "/opened.txt", encoding: .utf8), "\(env.configPath):4:1:t.files", "config opens at the service's Label")

        XCTAssertThrowsError(try ops.open(dir + "/missing", service: s, config: config))
        var failing = s
        failing.openCommand = "echo nope >&2; exit 3"
        XCTAssertThrowsError(try ops.open(env.configPath, service: failing, config: config)) { XCTAssertTrue("\($0)".contains("nope")) }
    }
}

final class ServiceFormTests: XCTestCase {
    var dir = ""
    var env: Env!

    override func setUp() {
        dir = NSTemporaryDirectory() + "lk-form-" + UUID().uuidString
        try! FileManager.default.createDirectory(atPath: dir + "/logs", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/run.sh", contents: Data("#!/bin/sh\n".utf8))
        env = testEnv(dir, home: dir)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    /// Order of keys may change, the meaning must not.
    func assertSame(_ a: Service, _ b: Service, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.expandedPlist(home: "/h") as NSDictionary, b.expandedPlist(home: "/h") as NSDictionary, file: file, line: line)
        func t(_ x: String?) -> String { (x ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        XCTAssertEqual([a.domain.rawValue, "\(a.enabled)", t(a.description), t(a.openCommand)],
                       [b.domain.rawValue, "\(b.enabled)", t(b.description), t(b.openCommand)], file: file, line: line)
        XCTAssertEqual(a.healthcheck, b.healthcheck, file: file, line: line)
    }

    func testJobRoundTrip() throws {
        let s = try Config.parse(sshYaml).services[0]
        let f = ServiceForm(service: s)
        XCTAssertEqual(f.kind, .job)
        XCTAssertEqual([f.interpreter, f.script, f.arguments], ["/bin/bash", "~/.ssh/ssh-add-gits-encryption.sh", ""])
        XCTAssertTrue(f.runAtLoad && f.startOnMount)
        XCTAssertEqual(f.extraYAML, "")
        assertSame(try f.build(), s)
    }

    func testServerRoundTripKeepsWhatTheFormHasNoControlFor() throws {
        let s = try Config.parseService(yaml: """
        domain: system
        enabled: false
        open_command: code "$ABSOLUTE_PATH_TO_FILE"
        healthcheck: { command: "curl -f localhost:3000", interval: 20, retries: 2 }
        Label: com.me.api
        ProgramArguments: [/usr/local/bin/node, ~/srv/server.js, --port, "3000"]
        WorkingDirectory: ~/srv
        EnvironmentVariables: { NODE_ENV: production, PORT: "3000" }
        RunAtLoad: true
        KeepAlive: { SuccessfulExit: false }
        ThrottleInterval: 30
        StandardOutPath: ~/Library/Logs/api.log
        StandardErrorPath: ~/Library/Logs/api.err.log
        Nice: 5
        ProcessType: Background
        StartOnMount: true
        """)
        let f = ServiceForm(service: s)
        XCTAssertEqual(f.kind, .server)
        XCTAssertEqual(f.restart, .onFailure)
        XCTAssertEqual([f.interpreter, f.script, f.arguments, f.throttle], ["/usr/local/bin/node", "~/srv/server.js", "--port\n3000", "30"])
        XCTAssertEqual(f.environment, "NODE_ENV=production\nPORT=3000")
        XCTAssertTrue(f.healthEnabled)
        XCTAssertEqual(try Config.parsePairs(yaml: f.extraYAML).map(\.key), ["Nice", "ProcessType", "StartOnMount"])
        assertSame(try f.build(), s)
    }

    func testCommandWithoutAScriptFileAndDirectProgramRoundTrip() throws {
        let inline = try Config.parseService(yaml: "Label: a.b\nProgramArguments: [/bin/sh, -c, \"echo hi; date\"]\nStartInterval: 60")
        let f = ServiceForm(service: inline)
        XCTAssertEqual([f.interpreter, f.script, f.arguments, f.startInterval], ["/bin/sh", "", "-c\necho hi; date", "60"])
        assertSame(try f.build(), inline)

        let direct = try Config.parseService(yaml: "Label: a.c\nProgramArguments: [/usr/local/bin/tool, serve]\nKeepAlive: { PathState: { /tmp/x: true } }")
        let g = ServiceForm(service: direct)
        XCTAssertEqual([g.interpreter, g.script, g.arguments], ["", "/usr/local/bin/tool", "serve"])
        XCTAssertEqual(g.restart, .custom)
        // the form always starts a server when it is loaded
        var expected = direct
        expected.plist.append(.init("RunAtLoad", .bool(true)))
        assertSame(try g.build(), expected)
    }

    func testEmptyFormNamesEveryMissingValue() {
        let p = ServiceForm().validate(env: env, otherLabels: [])
        XCTAssertFalse(p.isValid)
        XCTAssertEqual(Set(p.errors.keys), ["label", "script"])
    }

    func testValidation() {
        var f = ServiceForm()
        f.label = "com.me.job"
        f.script = "~/run.sh"
        f.stdoutPath = "~/logs/job.log"
        f.stderrPath = "~/logs/job.log"
        XCTAssertEqual(f.validate(env: env, otherLabels: []).errors, [:])
        XCTAssertEqual(f.validate(env: env, otherLabels: ["com.me.job"]).errors.keys.sorted(), ["label"])

        f.label = "has space"
        f.script = "~/missing.sh"
        f.interpreter = "bash"
        f.workingDirectory = "~/nope"
        f.environment = "OK=1\nbroken"
        f.stdoutPath = "~/nodir/x.log"
        f.startInterval = "soon"
        f.runAtLoad = false
        f.extraYAML = "RunAtLoad: true\nlower: 1"
        let e = f.validate(env: env, otherLabels: []).errors
        XCTAssertEqual(e.keys.sorted(), ["environment", "extraYAML", "interpreter", "label", "script", "startInterval", "stdoutPath", "workingDirectory"])

        // a script which nothing would ever start
        var never = ServiceForm()
        never.label = "a.never"
        never.script = "~/run.sh"
        never.runAtLoad = false
        XCTAssertEqual(never.validate(env: env, otherLabels: []).errors.keys.sorted(), ["triggers"])
        never.extraYAML = "WatchPaths: [/tmp/x]"
        XCTAssertTrue(never.validate(env: env, otherLabels: []).isValid)

        // not executable and nothing to run it with
        var d = ServiceForm()
        d.label = "a.b"
        d.script = "~/run.sh"
        d.interpreter = ""
        XCTAssertEqual(d.validate(env: env, otherLabels: []).errors["script"], "Not executable: choose what to run it with, or chmod +x it")

        // server: health check fields are required only when it is switched on
        var s = ServiceForm()
        s.kind = .server
        s.label = "a.srv"
        s.script = "~/run.sh"
        XCTAssertTrue(s.validate(env: env, otherLabels: []).isValid)
        XCTAssertTrue(s.validate(env: env, otherLabels: []).warnings.contains { $0.hasPrefix("No health check") })
        s.healthEnabled = true
        s.healthInterval = "2"
        s.healthRetries = ""
        XCTAssertEqual(s.validate(env: env, otherLabels: []).errors.keys.sorted(), ["healthCommand", "healthInterval", "healthRetries"])
        s.extraYAML = "Nice: [unclosed"
        XCTAssertNotNil(s.validate(env: env, otherLabels: []).errors["extraYAML"])
    }

    func testInterpreterGuess() {
        XCTAssertEqual(ServiceForm.interpreter(forFile: "/x/a.sh", nodePaths: []), "/bin/bash")
        XCTAssertEqual(ServiceForm.interpreter(forFile: "/x/server.js", nodePaths: ["/n/node"]), "/n/node")
        XCTAssertNil(ServiceForm.interpreter(forFile: "/x/server.js", nodePaths: []))
        XCTAssertEqual(ServiceForm.interpreter(forFile: "/bin/ls", nodePaths: []), "")
    }
}

final class OpenCommandTests: XCTestCase {
    func testTildeIsExpandedWhereAShellWouldNot() {
        let cmd = """
        "~/Workspace/vscode/Visual Studio Code.app/Contents/Resources/app/bin/code" \\
          --folder-uri "file://~/Workspace/play app" --user-data-dir=~/data \\
          --goto "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN" ~/x a~/b ~user/c
        """
        XCTAssertEqual(Ops.expandTilde(inCommand: cmd, home: "/Users/me"), """
        "/Users/me/Workspace/vscode/Visual Studio Code.app/Contents/Resources/app/bin/code" \\
          --folder-uri "file:///Users/me/Workspace/play app" --user-data-dir=/Users/me/data \\
          --goto "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN" /Users/me/x a~/b ~user/c
        """)
    }

    func testEveryFileOfAServiceOpensWithItsCommandAndThereIsNoGlobalOne() throws {
        let dir = NSTemporaryDirectory() + "lk-oc-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir + "/my project", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var env = testEnv(dir, home: dir)
        env.configPath = dir + "/config.yaml"
        let text = """
        open_command: printf 'global %s' "$ABSOLUTE_PATH_TO_FILE" > "~/opened.txt"
        services:
          - Label: t.own
            open_command: printf 'own %s in %s' "$ABSOLUTE_PATH_TO_FILE" "file://~/my project" > "~/opened.txt"
            ProgramArguments: [/bin/sh, ~/run.sh]
          - Label: t.plain
            ProgramArguments: [/bin/sh, ~/run.sh]
        """
        try text.write(toFile: env.configPath, atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: dir + "/run.sh", contents: Data())
        let config = try Config.load(path: env.configPath)
        let ops = Ops(env: env, client: FakeLaunchctl())
        func opened() throws -> String { try String(contentsOfFile: dir + "/opened.txt", encoding: .utf8) }

        try ops.open(dir + "/run.sh", service: config.services[0], config: config)
        XCTAssertEqual(try opened(), "own \(dir)/run.sh in file://\(dir)/my project")
        try ops.open(env.configPath, service: config.services[0], config: config)
        XCTAssertEqual(try opened(), "own \(env.configPath) in file://\(dir)/my project", "the config too")
        // no own command: the default app, never the old global command
        XCTAssertNil(ops.openCommand(for: dir + "/run.sh", service: config.services[1], config: config))
        XCTAssertNil(ops.openCommand(for: env.configPath, service: nil, config: config))
    }
}

final class GroupingTests: XCTestCase {
    func testHealthCheckIsFoldedIntoItsServiceNotListedAsAnother() throws {
        let dir = NSTemporaryDirectory() + "lk-grp-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir + "/agents", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let env = testEnv(dir, home: dir)
        let config = try Config.parse("""
        services:
          - Label: a.srv
            ProgramArguments: [/bin/sleep, "600"]
            KeepAlive: true
            healthcheck: { command: "true" }
          - Label: b.job
            ProgramArguments: [/bin/sh, -c, "true"]
            RunAtLoad: true
        """).resolved(env)
        let fake = FakeLaunchctl()
        fake.loaded[env.serviceTarget(.user, "a.srv.healthcheck")] = "x = {\n\tstate = not running\n\truns = 4\n\tlast exit code = 1\n}"
        let flat = Inspector(env: env, client: fake).reports(config)
        XCTAssertEqual(flat.map(\.label), ["a.srv", "a.srv.healthcheck", "b.job"], "sync still sees both launchd jobs")
        let rows = Inspector.grouped(flat)
        XCTAssertEqual(rows.map(\.label), ["a.srv", "b.job"])
        XCTAssertEqual(rows[0].health, "FAILING")
        XCTAssertNil(rows[1].health)
        XCTAssertTrue(rows[0].checks.contains { $0.name == "healthcheck" && $0.message.contains("FAILED") })
        // its plist is not generated yet: reported on the service, and it is one of the service's files
        XCTAssertTrue(rows[0].checks.contains { $0.name == "healthcheck" && $0.level == .fail && $0.message.contains("a.srv.healthcheck") })
        XCTAssertTrue(Ops(env: env, client: fake).files(config.services[0]).contains { $0.title == "healthcheck plist" })

        fake.loaded[env.serviceTarget(.user, "a.srv.healthcheck")] = "x = {\n\tstate = not running\n\truns = 4\n\tlast exit code = 0\n}"
        XCTAssertEqual(Inspector.grouped(Inspector(env: env, client: fake).reports(config))[0].health, "healthy")

        // launchd prints the inline script of the health-check job over many lines: still the same definition
        let script = config.services[1]["ProgramArguments"]!.stringArray!
        fake.loaded[env.serviceTarget(.user, "a.srv.healthcheck")] = "x = {\n\tstate = not running\n\targuments = {\n"
            + script.joined(separator: "\n").split(separator: "\n").map { "\t\t\($0)\n" }.joined() + "\t}\n\truns = 4\n\tlast exit code = 0\n}"
        let hc = Inspector(env: env, client: fake).reports(config)[1]
        XCTAssertTrue(hc.loadedMatchesFile, "\(hc.checks)")
    }
}

final class HealthTryTests: XCTestCase {
    func testRunsOnceWithLaunchdEnvironmentAndReportsExitCodeAndOutput() {
        let ops = Ops(env: testEnv(), client: FakeLaunchctl())
        let ok = ops.tryHealthcheck("echo fine; echo $PATH")
        XCTAssertTrue(ok.healthy)
        XCTAssertEqual(ok.output, "fine\n/usr/bin:/bin:/usr/sbin:/sbin")
        let bad = ops.tryHealthcheck("echo broken >&2; exit 7")
        XCTAssertEqual(bad.exitCode, 7)
        XCTAssertEqual(bad.output, "broken")
        XCTAssertEqual(ops.tryHealthcheck("definitely-not-a-command-xyz").exitCode, 127)
    }
}

final class LogTests: XCTestCase {
    func testClearEmptiesTheFilesAndStripRemovesColorCodes() throws {
        let dir = NSTemporaryDirectory() + "lk-log-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let env = testEnv(dir, home: dir)
        let s = try Config.parseService(yaml: "Label: a.b\nProgram: /bin/true\nStandardOutPath: ~/o.log\nStandardErrorPath: ~/e.log")
        try "out\n".write(toFile: dir + "/o.log", atomically: true, encoding: .utf8)
        let ops = Ops(env: env, client: FakeLaunchctl())
        try ops.clearLogs(s)   // e.log does not exist yet: not an error
        XCTAssertEqual(try String(contentsOfFile: dir + "/o.log", encoding: .utf8), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/e.log"))

        XCTAssertEqual(Ops.stripANSI("a \u{1B}[33m>x<\u{1B}[0m \u{1B}[1;32mok\u{1B}[0m [not a code]"), "a >x< ok [not a code]")
    }
}

final class BootstrapFailureTests: XCTestCase {
    final class Failing: LaunchctlClient {
        var disabled = ""
        var loadedAfter = false
        func launchctl(_ args: [String]) -> CmdResult {
            switch args[0] {
            case "bootstrap": return CmdResult(status: 5, err: "Bootstrap failed: 5: Input/output error")
            case "print": return loadedAfter ? CmdResult(status: 0, out: "x = {\n\tstate = running\n}") : CmdResult(status: 113)
            case "print-disabled": return CmdResult(status: 0, out: disabled)
            default: return CmdResult(status: 0)
            }
        }
    }

    func testTheSameLaunchdErrorIsExplainedByItsRealCause() throws {
        let dir = NSTemporaryDirectory() + "lk-boot-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir + "/agents", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let env = testEnv(dir, home: dir)
        let s = Service(plist: [.init("Label", .string("t.one")), .init("Program", .string("/bin/true"))])
        let path = env.plistPath(s)
        let client = Failing()
        let exec = Executor(env: env, client: client)
        func failure() -> String {
            do { try exec.perform(.bootstrap(domainTarget: env.domainTarget(.user), path: path), domain: .user, config: Config()); return "" }
            catch { return "\(error)" }
        }
        XCTAssertTrue(failure().contains("missing or cannot be parsed"))
        try PlistGenerator.generate(s, env: env).write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertTrue(failure().contains("Login Items & Extensions"), "only when nothing else explains it")
        client.disabled = "\t\"t.one\" => disabled\n"
        let disabled = failure()
        XCTAssertTrue(disabled.contains("marked as disabled"))
        XCTAssertFalse(disabled.contains("Login Items"))
        client.loadedAfter = true
        XCTAssertEqual(failure(), "", "already loaded is not an error")
    }
}

final class EnvironmentRowsTests: XCTestCase {
    func testRowsRoundTripAndValidation() {
        let rows = ServiceForm.environmentRows("PATH=/a:/b\nURL=http://x?a=b\n\nEMPTY=")
        XCTAssertEqual(rows.map(\.name), ["PATH", "URL", "EMPTY"])
        XCTAssertEqual(rows.map(\.value), ["/a:/b", "http://x?a=b", ""])
        XCTAssertEqual(ServiceForm.environmentText(rows + [("", ""), (" NEW ", "1")]), "PATH=/a:/b\nURL=http://x?a=b\nEMPTY=\nNEW=1")

        var f = ServiceForm()
        f.label = "a.b"
        f.interpreter = "/bin/sh"
        f.arguments = "-c\ntrue"
        let env = testEnv()
        f.environment = "A=1\nB=2"
        XCTAssertNil(f.validate(env: env, otherLabels: []).errors["environment"])
        f.environment = ServiceForm.environmentText([("", "orphan value")])
        XCTAssertEqual(f.validate(env: env, otherLabels: []).errors["environment"], "A variable has a value but no name")
        f.environment = "A=1\nA=2"
        XCTAssertEqual(f.validate(env: env, otherLabels: []).errors["environment"], "`A` is set more than once")
        f.environment = "MY-VAR=1"
        XCTAssertNotNil(f.validate(env: env, otherLabels: []).errors["environment"])
    }
}
