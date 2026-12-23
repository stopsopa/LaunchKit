# LaunchKit — context

The whole program in one document: what it is, how it is built, and why each part is the way it
is. Written for somebody (human or AI agent) who has to change it without reading every file first.

Related documents: `README.md` (how to use it), `PLAN.md` (the original plan and the reasoning
before the first line of code), `RELEASE.md` (how a version gets out), `AGENTS.md` (rules for AI
agents working here).

## 1. What it is

A macOS tool to run scripts and servers at login or at boot through **launchd**, driven by one
config file.

Two kinds of things are managed, the same way:

| kind | what it is | launchd keys behind it |
| --- | --- | --- |
| **script** | started by a trigger (login, boot, volume mount, interval), does its job, exits | `RunAtLoad`, `StartOnMount`, `StartInterval` |
| **server** | meant to run all the time, restarted when it stops | `RunAtLoad` + `KeepAlive` (+ `ThrottleInterval`) |

Three ways to use it, all on top of the same library:

- `~/.launchkit/config.yaml`, edited by hand
- the `launchkit` command line tool
- the LaunchKit app: a window opened to inspect and manage, then closed

## 2. The four rules everything follows

1. **launchd is the launcher, LaunchKit is not.** LaunchKit generates plists, registers them and
   reports. No process of LaunchKit stays running. Closing, deleting or crashing the app cannot stop
   a service from starting. Even the health check is a launchd job, not a LaunchKit loop.
2. **`config.yaml` is the single source of truth.** Every plist is derived from it and can be
   regenerated at any time. Nothing is ever read back from a plist into the config.
3. **1:1 with launchd.** A PascalCase key in the config *is* the launchd plist key, copied verbatim.
   LaunchKit invents as little as possible; its own keys are lowercase and few.
4. **Config first, then launchd.** Every change from the app or the CLI is written to the config
   and then synced. The app never changes launchd in a way the config does not describe. (The one
   deliberate exception: Stop / Start, see 7.3.)

## 3. Layout of the repository

```
Package.swift                 SwiftPM, tools 5.9 (Swift 5 language mode), macOS 13+
Sources/
  LaunchKitCore/              all logic, no UI. Everything testable lives here
    Value.swift               plist-compatible value which keeps key order; ~ expansion
    Config.swift              Service, Config, Healthcheck; YAML in and out; validation
    Env.swift                 where things live (paths, uid); BuildInfo (version label)
    PlistGenerator.swift      Service -> plist XML; reading and diffing plists
    Launchctl.swift           the only door to launchd (protocol + real client); output parsers
    Checks.swift              Inspector: one ServiceReport per service, grouping, orphans
    Sync.swift                Planner (pure) + Executor (does it); load-failure diagnosis
    Ops.swift                 run, start, stop, restart, simulate, logs, files, open, health try
    ServiceForm.swift         the add/edit form as data: Service <-> fields, validation
    Templates.swift           text of a new config, example open command
  launchkit/main.swift        the CLI (swift-argument-parser)
  LaunchKitApp/               the app (SwiftUI)
    App.swift                 window, table, detail tabs, splitter, small shared views
    Model.swift               state of the window; runs work off the main thread
    ServiceEditor.swift       the add/edit sheet (draws ServiceForm)
Tests/LaunchKitCoreTests/
  CoreTests.swift             unit tests, launchd faked
  IntegrationTests.swift      real launchd, throwaway jobs in a temp directory
Resources/                    Info.plist, AppIcon.icns, icons/ (svg files, see ai.md)
scripts/                      build-app.sh, package-app.sh, install-app.sh, test-ci.sh, make-icon.swift
xx.ts                         menu of project commands (build, run, dev, test, package, install)
.github/workflows/            ci.yml, release.yml (release-please)
```

Dependencies: `Yams` (YAML), `swift-argument-parser`. Nothing else.

Rule of thumb for where code goes: if it can be decided without a window, it belongs in
`LaunchKitCore`. The app and the CLI only present.

## 4. Where things live on the machine

| what | path |
| --- | --- |
| config | `~/.launchkit/config.yaml` (`config.yaml.bak` = the file before the last rewrite) |
| backups of adopted hand-written plists | `~/.launchkit/backups/` |
| plists of `domain: user` | `~/Library/LaunchAgents/<Label>.plist` |
| plists of `domain: system` | `/Library/LaunchDaemons/<Label>.plist` (root:wheel) |
| logs | wherever `StandardOutPath` / `StandardErrorPath` of a service point |
| window size, pane height, tab | preferences of `com.stopsopa.launchkit` |
| installed app | `~/Applications/LaunchKit.app` (`xx install`) |
| CLI | inside the app: `LaunchKit.app/Contents/Resources/launchkit`, linked into `/usr/local/bin` |

The CLI sits in `Resources`, not in `MacOS`: the filesystem is case-insensitive, so
`MacOS/launchkit` and `MacOS/LaunchKit` would be one file.

`Env` holds all these paths and can be redirected for tests: `LAUNCHKIT_HOME`,
`LAUNCHKIT_AGENTS_DIR`, `LAUNCHKIT_DAEMONS_DIR`, and the CLI options `--config`, `--home`.
Under root (`sudo`, or the admin prompt of the app) the home is the invoking user's, never root's.

## 5. The config

```yaml
version: 1
services:
  - domain: user            # LaunchKit key
    enabled: true           # LaunchKit key
    description: |          # LaunchKit key
      Notes.
    open_command: |         # LaunchKit key
      "~/Apps/Visual Studio Code.app/Contents/Resources/app/bin/code" \
        --folder-uri "file://~/Workspace/my-project" \
        --goto "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN"
    healthcheck:            # LaunchKit key
      command: curl -fsS --max-time 5 http://localhost:3000/health
      interval: 30
      retries: 3
    Label: com.example.api            # launchd keys from here on
    ProgramArguments: [/path/to/node, ~/srv/api/server.js]
    WorkingDirectory: ~/srv/api
    EnvironmentVariables: { PATH: "/opt/homebrew/bin:/usr/bin:/bin" }
    RunAtLoad: true
    KeepAlive: true
    StandardOutPath: ~/Library/Logs/api.log
    StandardErrorPath: ~/Library/Logs/api.log
```

### 5.1 Two kinds of keys

- **First letter uppercase = launchd key.** Kept in `Service.plist` as ordered pairs and copied into
  the plist as is. Any key launchd knows works, also ones LaunchKit has never heard of.
- **Lowercase = LaunchKit key.** Exactly five: `domain`, `enabled`, `description`, `open_command`,
  `healthcheck`. An unknown lowercase key is an error (a typo must not be silently ignored).

Top level: `version` (must be 1) and `services`. A top-level `open_command` of an older config is
accepted and ignored (there was a global open command once, removed: files are always opened in
the scope of one service).

### 5.2 LaunchKit keys

| key | meaning |
| --- | --- |
| `domain` | `user`: plist in `~/Library/LaunchAgents`, loaded at login into `gui/<uid>`, runs as you, has your Keychain, ssh-agent and GUI. `system`: plist in `/Library/LaunchDaemons`, loaded at boot into `system`, runs as root, no user session. Default `user` |
| `enabled` | the permanent on/off switch. `false`: stays in the config, launchd does not load it (unloaded + `launchctl disable`). Default `true` |
| `description` | notes. Emitted as the XML comment at the top of the plist. The place for comments, because `#` comments do not survive a rewrite of the YAML |
| `open_command` | how "Open" shows the files of this service, see 7.6 |
| `healthcheck` | restart a server which is alive but not answering, see 7.5 |

### 5.3 `~/`

Every string value of a launchd key which is `~` or starts with `~/` is expanded to the home
directory when the plist is generated, at any depth (`ProgramArguments`, paths, values of
`EnvironmentVariables`, `WatchPaths`...). launchd itself never expands `~`. A value which only
*contains* `~/` (inside `sh -c "..."`) is left alone. For `domain: system` it is the home of the
owner of the config, not of root.

In `open_command` the expansion is wider (see 7.6).

### 5.4 Typing and validation

YAML scalars are typed deliberately narrowly (`Config.resolvePlain`): unquoted `true` / `false` are
booleans, integers are integers, decimals are numbers, everything else is a string (`yes`, `on`,
`null` included). Quoted is always a string.

`Service.validate()` checks the common launchd keys by type (`Label`, `Program`,
`ProgramArguments`, `RunAtLoad`, `StartOnMount`, `StartInterval`, `StartCalendarInterval`,
`KeepAlive`, `WatchPaths`, `QueueDirectories`, `WorkingDirectory`, `RootDirectory`,
`EnvironmentVariables`, `StandardOutPath`, `StandardErrorPath`, `StandardInPath`, `UserName`,
`GroupName`, `ProcessType`, `ThrottleInterval`, `ExitTimeOut`, `Nice`, `Umask`,
`AbandonProcessGroup`, `LowPriorityIO`, `Disabled`, `LimitLoadToSessionType`). Other PascalCase
keys pass through with an "info" notice. `Label` and one of `Program` / `ProgramArguments` are
required. `Config.validate()` refuses a `Label` used twice. A service with a validation failure is
never acted on by sync.

### 5.5 Writing the config

`Config.save` rewrites the whole file through Yams and keeps the previous one as
`config.yaml.bak`. Key order of each service is preserved (that is why `Value.dict` is a list of
pairs, not a dictionary). YAML `#` comments are lost: no Swift YAML library keeps them. Strings
which would be read back as another type (`"5"`, `"true"`, `""`, `"~"`) are written quoted,
multi-line strings as `|` blocks.

## 6. From config to launchd

```
config.yaml ──parse──> Config ──resolved(env)──> Config + health-check jobs
                                                        │
                      Inspector.reports ────────────────┤   what is true now (files + launchd)
                                                        ▼
                                             [ServiceReport]  ── Inspector.grouped ──> rows shown
                                                        │
                      Planner.plan (pure) ──────────────┤   what has to change
                                                        ▼
                                                  [PlanItem]  ── shown to the user first
                                                        │
                      Executor.execute ─────────────────┘   writes plists, talks to launchctl
```

### 6.1 Generating a plist

`PlistGenerator.generate`: expand `~`, serialize as XML plist, insert a comment before `<plist`:

```
<!--
Generated by LaunchKit from ~/.launchkit/config.yaml
Edit the config and run `launchkit sync`. Changes made in this file will be overwritten.

<description>
-->
```

`--` inside the description is defused (`- -`), it is illegal in an XML comment. The file name is
always `<Label>.plist`. Every generated file is checked with `plutil -lint`.

The text **"Generated by LaunchKit"** is the ownership marker: only files carrying it are ever
deleted by LaunchKit (see orphans, 6.4). Plists of other software are never touched.

### 6.2 Inspecting: `ServiceReport`

`Inspector.report` produces, for one service, the facts and a list of `Check(name, level, message)`
with levels `ok < info < warn < fail`:

| check | what it says |
| --- | --- |
| `config` | validation of the entry |
| `sync` | plist on disk compared with what the config generates now, **semantically** (parsed dictionaries, not bytes): in sync / differs (with a per-key diff) / missing / unreadable. "In sync but not generated by LaunchKit" is only an info |
| `permissions` | owner and mode launchd accepts: user = yours, not group/world-writable; system = root:wheel 644. launchd silently refuses anything else |
| `program` | executable is an absolute path, exists, is executable; the script argument of an interpreter exists; log directories exist (launchd does not create them); working directory exists; quarantine attribute; version-manager shim used as the program |
| `privacy` | files under `~/Documents`, `~/Desktop`, `~/Downloads`, iCloud or `/Volumes`: macOS can block launchd jobs there without a prompt |
| `root safety` | system domain only: whatever a root daemon runs must be owned by root and not writable by others |
| `loaded` | launchd runs an older definition than the file (program, arguments or log paths differ): needs reload |
| `state` | enabled / disabled / loaded / running / runs / last exit code, in words |
| `restart` | the restart policy in words (derived from `KeepAlive`, `ThrottleInterval`, `StartInterval`) |
| `healthcheck` | the health check of the service, and (after grouping) its result and problems |

What launchd knows comes from `launchctl print <target>` (parsed by `JobState.parse`: state, pid,
runs, last exit code, program, arguments, stdout/stderr path) and `launchctl print-disabled`.
An argument with several lines (the inline script of a health-check job) is printed by launchd
over several lines, so arguments are compared line by line.

`runs` and `last exit code` reset whenever a job is loaded, so after a login or boot
**`runs >= 1` means "it ran in this session"**. That is the answer to "did it launch".

### 6.3 Planning and executing a sync

`Planner.plan` is a pure function: reports + orphans -> actions per service. Per service:

1. plist missing or different from config -> `write` (an existing file without the marker is
   first copied to `~/.launchkit/backups/`: `backup`)
2. wrong owner/mode -> `fixPermissions`
3. enabled: loaded and something changed -> `bootout` then `bootstrap`; marked disabled in launchd
   -> `enable`; not loaded -> `bootstrap`
4. not enabled: loaded -> `bootout`; not marked disabled -> `disable`

Options: `domains` (user and system are synced separately, system needs root), `only` (a set of
Labels), `adopt` (false = do not rewrite a hand-written plist which already equals the config;
used when saving from the app, so that saving one service never rewrites another one's file).

`Executor` performs the actions. Details which matter:

- unloading is asynchronous (a job started less than ~10 s ago lingers): `bootout` waits until
  launchd has really let go, up to 20 s, before anything is loaded again
- `bootstrap` is retried a few times
- a failed `bootstrap` is diagnosed, because launchd answers "5: Input/output error" for very
  different causes: already loaded (not an error), marked disabled in launchd, plist missing or
  broken, Label and file name disagree. Only when none fits, the message points to System
  Settings → Login Items & Extensions, and says what to look for there
- `RunAtLoad` jobs start as a side effect of every `bootstrap`

The plan is always shown before it is applied (CLI: printed, then "Apply? [y/N]"; app: a sheet).

### 6.4 Orphans

A plist with the marker whose Label is no longer in the config is an orphan: sync unloads and
deletes it. That is how removing a service from the config cleans up, and why the marker exists.

### 6.5 Health checks are a second job

`Config.resolved(env)` adds, for every service with `healthcheck:`, a derived service
`<Label>.healthcheck` (`Service.derivedFrom` set). Everything which inspects or syncs works on the
resolved config, so that job gets generated, loaded and removed like any other. `Config.save`
never writes derived services. `Inspector.grouped` folds its report back into the parent for
display: users see one service with a **Health** value, not two rows.

## 7. Behaviour, feature by feature

### 7.1 Script (runs once per trigger)

Nothing special: `RunAtLoad: true` (login / boot), optionally `StartOnMount`, `StartInterval`,
or any other launchd trigger. `launchkit run <label>` starts it through launchd and waits for the
exit code.

### 7.2 Server and its restart policy

The policy is launchd's `KeepAlive`, nothing added:

| config | policy |
| --- | --- |
| `KeepAlive: true` | always restarted when it exits |
| `KeepAlive: { SuccessfulExit: false }` | only after a non-zero exit |
| `KeepAlive: { Crashed: true }` | only when killed by a signal |
| absent | never restarted |

`ThrottleInterval` (default 10 s) is the minimum time between two starts. A server whose program
exits immediately therefore loops every 10 s; the `state` check says so and `runs` keeps growing.

launchd starts a job with `PATH=/usr/bin:/bin:/usr/sbin:/sbin` and reads none of the shell's
startup files. A script calling `node`, `pnpm`, brew tools needs `PATH` in
`EnvironmentVariables`. This is the most common reason for "works in the terminal, exits with 127
under launchd".

### 7.3 Start, Stop, Restart, and the On switch

| control | what it does | lasts |
| --- | --- | --- |
| **On switch** / `enable`, `disable` | writes `enabled` in the config, then loads or unloads + `launchctl enable/disable` | until switched back, survives logins |
| **Stop** | `bootout`: unloads the job. The only way to stop a kept-alive job, a signal would be answered by an immediate restart | until Start, a Sync, or the next login/boot |
| **Start** | loads it if it was stopped, else `kickstart`. For a server: reports "running" once it stayed up 2 s. For a script: waits for the exit code | |
| **Restart** | `kickstart -k`: kills the instance and starts a new one | |

Stop is the one place where launchd differs from the config on purpose. A stopped service is
reported as "stopped" (warning), not as broken. A Sync loads it again, because the config says
enabled.

### 7.4 Simulating a login or boot

`launchkit simulate login|boot` unloads and loads every enabled service of the domain, which is
what launchd does at login/boot, and prints a result per service. Faithful for plist validity,
permissions, `RunAtLoad`, the launchd environment. Not for cold-start conditions (network, volumes,
Keychain are already available).

### 7.5 Health check

launchd only notices a process which **exits**. A server which hangs is never restarted by
`KeepAlive`. `healthcheck:` generates a job with `StartInterval: <interval>` running this script:

1. the service is not loaded (stopped) -> exit 0, do nothing
2. run `command` up to `retries` times, 5 s apart; the first success -> exit 0
3. all failed -> write a line into the log, `launchctl kickstart -k <service>`, exit 1

So "last exit code of the health-check job" is the health: 0 = healthy. Its output goes to the
log of the service, where one would look for a restart. Defaults: interval 30, retries 3; minimum
interval 5. A slow-starting server needs enough retries to come up.

The form can run the command once ("Run now") with launchd's minimal environment and shows exit
code, duration and output. It restarts nothing.

### 7.6 Files and the open command

Files of a service (`Ops.files`): config, plist, health-check plist, log (or stdout log + stderr
log), script (or program), working directory.

"Open" runs the service's `open_command` in `/bin/sh`, for every one of those files, the config
included, with:

| variable | value |
| --- | --- |
| `$ABSOLUTE_PATH_TO_FILE` | the file |
| `$LINE` | last line for a log; the line of the service's `Label:` for the config; otherwise 1 |
| `$COLUMN` | 1 |
| `$LABEL` | Label of the service |

Before running, `~/` is expanded wherever a path can start: at the beginning, after a space, a
quote, `=`, `:`, `(` and after `file://`. A shell would not do that inside quotes or an url.

No `open_command`: the default app of macOS. There is no global command by design: nothing is
opened outside of a service, and a service command can open its own project first.

### 7.7 Logs

Logs are the plain files of `StandardOutPath` / `StandardErrorPath`, appended by launchd, never
rotated. The log view tails them and strips terminal color codes for display. "Clear" truncates
the files (launchd keeps writing at the new end). A second view shows launchd's own log
(`/var/log/com.apple.xpc.launchd/launchd.log`) filtered by the Label: the place to look when a job
never started.

### 7.8 System domain

Plists in `/Library/LaunchDaemons`, target `system`, everything as root.

- CLI: `sudo launchkit sync --system`; `start` / `stop` / `restart` with sudo
- app: an administrator prompt (`osascript ... with administrator privileges`) which runs that same
  CLI with `--home` and `--config`, so root uses your config
- no privileged helper (it would need Developer ID signing and notarization)
- the config lives in your home and daemons run as root, so: nothing changes without the prompt,
  plists are written root:wheel 644, and the `root safety` check fails for any file a daemon runs
  which you could modify without root

Automated tests do not cover the system domain.

## 8. The CLI

`launchkit <command>`, default command `status`. Global options: `--config`, `--home`.

| command | does |
| --- | --- |
| `status [label] [--raw]` | one line per service: type, domain, enabled, plist, perms, health, state. `--raw`: `launchctl print` |
| `check [label]` | every check with its message. Exit code 1 on any failure |
| `sync [labels] [-n] [-y] [--system]` | plan, confirmation, apply |
| `enable` / `disable <label>` | the On switch |
| `start` / `stop` / `restart <label>` | 7.3 |
| `run <label> [--direct] [--timeout]` | start and wait for the exit code; `--direct` runs it in the current shell, to compare environments |
| `logs <label> [-f] [-n N] [--launchd]` | the service's log, or launchd's log about it |
| `files <label>` | its files |
| `open <label> [file] [--reveal]` | open one of them with `open_command`, or show it in Finder |
| `simulate login\|boot` | 7.4 |
| `plist <label>` | print the generated plist, write nothing |
| `init` | create an empty config |

`--version` prints the build label (see 10).

## 9. The app

A normal windowed app. Quit = gone, nothing stays in the menu bar or in the background.

**Window.** Top: the table. Bottom: detail of the selected service. Between them a draggable bar
(own implementation: `VSplitView` cannot report its position). Size and position of the window,
height of the bottom pane and the selected tab are remembered between launches.

**Table**, one row per service: status mark (worst check), On switch, Label, Type (script /
server), Domain, Plist (in sync / differs / missing), Perms, Health, State. A health check is not
a row. Context menu: Sync, Start, Stop, Restart, Edit, Reveal plist, Remove.

**Banners** above the table: config error; services where launchd does not run what the config
says (config edited and not synced), with "Sync now…"; orphans.

**Toolbar:** Refresh, Sync All, Simulate Login, Add. All checks also re-run when the app becomes
active.

**Detail tabs:** Checks, Logs (with Clear), launchd log, Plist (generated), launchctl (raw), Files
(Copy / Open / Open in Finder per file). Every tab has "Copy all": checks and files as
`label: value` lines. Buttons Sync, Start, Stop, Restart.

**Add / Edit sheet** (`ServiceEditor.swift` draws `ServiceForm`):

- first choice: **Script** or **Server**; it decides which sections follow (triggers, or restart
  policy + health check)
- Runs: at login as you / at boot as root. Enabled checkbox
- Label, description
- what to run: script or program (Browse), "Run with" (interpreter, guessed from the file:
  `.sh` -> bash, `.js` -> a real node binary found on the machine, never a shim), arguments,
  working directory, environment (one row per variable, add / remove, "Set PATH from my shell")
- logs (Browse, "errors go to the same file", a suggested path)
- advanced: open command, other launchd keys as YAML
- validation while typing, the message under the field, Save disabled until valid
- a **YAML** tab with the raw entry of the same service, switchable both ways

What the form has no control for (any other launchd key, a custom `KeepAlive`) is kept in "other
launchd keys", so editing a hand-written service loses nothing. `ServiceForm(service:)` and
`build()` are tested to round-trip.

**Model.** `Model` (main actor) holds the config, the flat reports (for planning) and the grouped
rows (for display). Every action goes through `perform`: runs off the main thread, then re-inspects
everything, so the table always shows the real state after an action. Errors are shown in one
alert; a button to Login Items appears only when the message itself sends the user there.

## 10. Build, version, release

`xx` (see `xx.ts`) is the menu of project commands:

| command | does |
| --- | --- |
| `xx run` | release build, replace the running app (never two instances) |
| `xx dev` | debug build attached to the terminal |
| `xx stop` | quit the app (services keep running) |
| `xx build` | only build `dist/LaunchKit.app` |
| `xx cli <args>` | the freshly built CLI |
| `xx test` / `xx test unit` | all tests / without launchd |
| `xx package` | `.dmg` + `.zip` in `dist/` |
| `xx install` | app to `~/Applications`, CLI link into `/usr/local/bin` |

`scripts/build-app.sh` compiles both products, assembles the bundle, writes the version from
`version.txt` into `Info.plist` and signs with the first code signing identity of the keychain
(ad-hoc if there is none). The label shown in the window and by `--version`
(`LaunchKitVersionLabel`): `v0.2.0` for a build of the release pipeline (`RELEASE=true`), the
first 5 characters of the commit for any other build, `dev` outside of a bundle.

`scripts/make-icon.swift` draws `Resources/AppIcon.icns` (a rocket on a night-sky tile) from paths;
the result is committed.

Releases: Conventional Commits -> release-please keeps a pull request "chore(main): release
x.y.z" -> merging it creates the tag and the GitHub release -> job `build` attaches `.dmg` and
`.zip`. Only release-please changes `version.txt`, the manifest and `CHANGELOG.md`. Details and
one-time repository setup: `RELEASE.md`.

## 11. Tests

- **Unit** (`CoreTests.swift`): launchd replaced by a fake `LaunchctlClient`. Config parsing and
  round trip, `~` expansion, plist generation (the first fixture is the hand-written plist this
  project started from), diff, planner cases, parsers of launchctl output, health-check job,
  grouping, form round trip and validation, open command, log clearing, load-failure diagnosis.
- **Integration** (`IntegrationTests.swift`): the real launchd of the logged in user, Labels
  `launchkit-test.*`, plists in a temp directory (launchd loads a plist from any path, so
  `~/Library/LaunchAgents` is not touched). Full lifecycle of a script; a kept-alive process with
  kill -> restart, stop / start / restart, and a health check restarting a live process.
  Skipped with `LAUNCHKIT_SKIP_INTEGRATION=1`, and in the pipelines (`scripts/test-ci.sh`): a
  runner is not guaranteed to have a login session.
- Not automated: the app's window, the system domain, a real logout or reboot.

## 12. Things which bite

- **Edited the config, nothing changed.** A plist is only regenerated by a sync. The app shows a
  banner; `launchkit check` says "plist differs from config".
- **Exit code 127 in a loop.** `PATH`, see 7.2.
- **Starts are spaced 10 s apart** by launchd (`ThrottleInterval`): a start right after a start
  pauses, and so does unloading a job which just started.
- **Saving from the app or `enable` / `disable` rewrites the YAML**: `#` comments are lost, the
  previous file is `config.yaml.bak`.
- **Sync loads everything enabled**, including a service which was only stopped.
- **macOS privacy (TCC)** can block a job touching protected folders, with no prompt at all.
- **Boot is not "ready"**: no network yet, volumes not mounted, no ordering between jobs. With
  FileVault, daemons start only after the disk is unlocked.
- **Login Items & Extensions** in System Settings lists every job (a script shows as `bash`, "Item
  from unidentified developer") and can switch it off; launchd then refuses to load it.
- **Version-manager shims** (`~/.asdf/shims/node`) depend on the shell setup. As the program of a
  service use the real binary; as part of `PATH` they work as long as the manager itself is on
  that `PATH` too.
