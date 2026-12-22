import Foundation

public struct CmdResult {
    public var status: Int32
    public var out: String
    public var err: String
    public init(status: Int32, out: String = "", err: String = "") {
        self.status = status
        self.out = out
        self.err = err
    }
    public var ok: Bool { status == 0 }
    public var message: String {
        let t = (err.isEmpty ? out : err).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "exit \(status)" : t
    }
}

/// The only door to launchd. Tests substitute a fake.
public protocol LaunchctlClient {
    func launchctl(_ args: [String]) -> CmdResult
}

public struct SystemLaunchctl: LaunchctlClient {
    public init() {}
    public func launchctl(_ args: [String]) -> CmdResult {
        Shell.run("/bin/launchctl", args)
    }
}

public enum Shell {
    public static func run(_ tool: String, _ args: [String], env: [String: String]? = nil, cwd: String? = nil) -> CmdResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let env { p.environment = env }
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return CmdResult(status: 127, err: "\(tool): \(error.localizedDescription)") }
        // Read stderr on another thread so neither pipe can fill up and block the child.
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        return CmdResult(
            status: p.terminationStatus,
            out: String(decoding: outData, as: UTF8.self),
            err: String(decoding: errData, as: UTF8.self)
        )
    }
}

/// What launchd currently knows about one job (parsed from `launchctl print`).
public struct JobState: Equatable {
    public var loaded = false
    public var running = false
    public var pid: Int?
    public var runs: Int?
    public var lastExit: Int?
    public var program: String?
    public var arguments: [String] = []
    public var stdoutPath: String?
    public var stderrPath: String?
    public var raw = ""

    public init() {}

    public static func parse(_ output: String) -> JobState {
        var s = JobState()
        s.loaded = true
        s.raw = output
        var inArguments = false
        var seenArguments = false
        var seenState = false
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if inArguments {
                if t == "}" { inArguments = false } else { s.arguments.append(t) }
                continue
            }
            if t == "arguments = {" && !seenArguments {
                inArguments = true
                seenArguments = true
                continue
            }
            guard let r = t.range(of: " = ") else { continue }
            let key = String(t[..<r.lowerBound]), value = String(t[r.upperBound...])
            switch key {
            case "state":
                if !seenState {
                    seenState = true
                    s.running = (value == "running")
                }
            case "pid": if s.pid == nil { s.pid = Int(value) }
            case "runs": if s.runs == nil { s.runs = Int(value) }
            case "last exit code": if s.lastExit == nil { s.lastExit = Int(value) }
            case "program": if s.program == nil { s.program = value }
            case "stdout path": if s.stdoutPath == nil { s.stdoutPath = value }
            case "stderr path": if s.stderrPath == nil { s.stderrPath = value }
            default: break
            }
        }
        return s
    }
}

public extension LaunchctlClient {
    func state(_ target: String) -> JobState {
        let r = launchctl(["print", target])
        return r.ok ? JobState.parse(r.out) : JobState()
    }

    /// Labels explicitly disabled in a domain's override database.
    func disabledLabels(_ domainTarget: String) -> Set<String> {
        parseDisabled(launchctl(["print-disabled", domainTarget]).out)
    }
}

/// Lines look like `"label" => disabled` (current macOS) or `"label" => true` (older).
public func parseDisabled(_ output: String) -> Set<String> {
    var out = Set<String>()
    for line in output.split(separator: "\n") {
        let parts = line.components(separatedBy: " => ")
        guard parts.count == 2 else { continue }
        let label = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
        let v = parts[1].trimmingCharacters(in: .whitespaces)
        if v == "disabled" || v == "true" { out.insert(label) }
    }
    return out
}
