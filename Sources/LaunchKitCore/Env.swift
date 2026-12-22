import Foundation

/// Where things live. Everything is overridable so tests never touch the real directories.
public struct Env {
    public var home: String
    public var configPath: String
    public var agentsDir: String
    public var daemonsDir: String
    public var backupsDir: String
    public var uid: uid_t
    public var isRoot: Bool

    public init(home: String, configPath: String, agentsDir: String, daemonsDir: String, backupsDir: String, uid: uid_t, isRoot: Bool) {
        self.home = home
        self.configPath = configPath
        self.agentsDir = agentsDir
        self.daemonsDir = daemonsDir
        self.backupsDir = backupsDir
        self.uid = uid
        self.isRoot = isRoot
    }

    /// `home` / `config` come from CLI flags (the GUI passes them when elevating, where there is no SUDO_USER).
    public static func detect(home homeOverride: String? = nil, config configOverride: String? = nil) -> Env {
        let vars = ProcessInfo.processInfo.environment
        let isRoot = geteuid() == 0
        var home = homeOverride ?? NSHomeDirectory()
        var uid = getuid()
        if isRoot {
            if homeOverride == nil, let sudoUser = vars["SUDO_USER"], let pw = getpwnam(sudoUser) {
                home = String(cString: pw.pointee.pw_dir)
            }
            // The user whose config this is = owner of the home directory.
            var st = stat()
            if stat(home, &st) == 0 { uid = st.st_uid }
        }
        let kitHome = vars["LAUNCHKIT_HOME"] ?? (home + "/.launchkit")
        return Env(
            home: home,
            configPath: configOverride ?? (kitHome + "/config.yaml"),
            agentsDir: vars["LAUNCHKIT_AGENTS_DIR"] ?? (home + "/Library/LaunchAgents"),
            daemonsDir: vars["LAUNCHKIT_DAEMONS_DIR"] ?? "/Library/LaunchDaemons",
            backupsDir: kitHome + "/backups",
            uid: uid,
            isRoot: isRoot
        )
    }

    public func plistDir(_ domain: Domain) -> String {
        domain == .user ? agentsDir : daemonsDir
    }

    public func plistPath(_ service: Service) -> String {
        plistDir(service.domain) + "/" + service.label + ".plist"
    }

    public func domainTarget(_ domain: Domain) -> String {
        domain == .user ? "gui/\(uid)" : "system"
    }

    public func serviceTarget(_ domain: Domain, _ label: String) -> String {
        domainTarget(domain) + "/" + label
    }

    /// `/Users/x/foo` -> `~/foo`, for display.
    public func abbreviate(_ path: String) -> String {
        path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
