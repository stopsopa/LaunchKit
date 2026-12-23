# LaunchKit

Run scripts and servers at login or boot on macOS through launchd, driven by one config file.

`~/.launchkit/config.yaml` is the source of truth. Plists in `~/Library/LaunchAgents` and
`/Library/LaunchDaemons` are generated from it. Nothing of LaunchKit keeps running: launchd starts
your scripts, the CLI and the app only manage and inspect. Design and reasoning: [PLAN.md](PLAN.md).
Releases: [RELEASE.md](RELEASE.md).

## Working on it

    xx run        build + (re)start the app, replaces a running instance
    xx dev        debug build attached to the terminal
    xx cli status the freshly built CLI
    xx test       unit tests + full lifecycles against real launchd (temp dir only)
    xx install    ~/Applications/LaunchKit.app + /usr/local/bin/launchkit

## Config

PascalCase keys are launchd keys, copied 1:1 (`man launchd.plist`); any key works. Lowercase keys
are LaunchKit's: `domain`, `enabled`, `description`, `open_command`, `healthcheck`. A leading `~/`
is expanded in every string value (a value that only *contains* `~/` is left alone).

### Run a script once per login / boot

    version: 1
    services:
      - domain: user            # user = on login, as you | system = on boot, as root
        enabled: true
        description: Notes; emitted as the comment at the top of the plist.
        Label: com.example.my-script
        ProgramArguments: [/bin/bash, ~/bin/my-script.sh]
        RunAtLoad: true
        StandardOutPath: ~/Library/Logs/my-script.log
        StandardErrorPath: ~/Library/Logs/my-script.log

### Keep a server running

      - Label: com.example.api
        ProgramArguments: [/Users/me/.asdf/installs/nodejs/22.18.0/bin/node, ~/srv/api/server.js]
        WorkingDirectory: ~/srv/api
        EnvironmentVariables: { NODE_ENV: production, PORT: "3000" }
        RunAtLoad: true
        KeepAlive: true                    # the restart policy, see below
        ThrottleInterval: 10               # at most one start per this many seconds
        StandardOutPath: ~/Library/Logs/api.log
        StandardErrorPath: ~/Library/Logs/api.log
        healthcheck:                       # optional
          command: curl -fsS --max-time 5 http://localhost:3000/health
          interval: 30                     # seconds between checks (default 30)
          retries: 3                       # failures in a row, 5 s apart, before a restart (default 3)

Restart policy is launchd's `KeepAlive`:

| value | meaning |
| --- | --- |
| `KeepAlive: true` | always restarted when it exits |
| `KeepAlive: { SuccessfulExit: false }` | restarted only after a non-zero exit |
| `KeepAlive: { Crashed: true }` | restarted only when killed by a signal |
| absent | never restarted, runs once per trigger |

Use the real path of `node` (`asdf which node`), not a version-manager shim: launchd jobs get
`PATH=/usr/bin:/bin:/usr/sbin:/sbin` and none of your shell setup. `check` warns about shims.

**Health checks.** launchd only notices a process that *exits*. A server which is alive but hung
is never restarted by `KeepAlive`. `healthcheck:` covers that: it generates a second launchd job,
`<Label>.healthcheck`, which runs the command every `interval` seconds and does
`launchctl kickstart -k` on the service after `retries` failures. It shows as its own row (last
exit 0 = healthy), writes restarts into the service's log, and does nothing while the service is
stopped. Give a slow-starting server enough `retries` to come up.

Logs are plain files appended by launchd and are not rotated.

### How "Open" shows files

Per service (in the app: Edit → Advanced), for every file in the Files list of that service
(config, plist, logs, script), typically opening its project first:

      - Label: com.example.api
        open_command: |
          "~/Workspace/vscode/Visual Studio Code.app/Contents/Resources/app/bin/code" \
            --folder-uri "file://~/Workspace/my-project" \
            --goto "$ABSOLUTE_PATH_TO_FILE:$LINE:$COLUMN"

The command runs in `/bin/sh` with `$ABSOLUTE_PATH_TO_FILE`, `$LINE`, `$COLUMN` and `$LABEL` set.
`~/` is expanded by LaunchKit, also inside quotes and `file://` urls where a shell would leave it.
`$LINE` is the last line for a log, the service's `Label:` line for the config, otherwise 1.
A service without `open_command` opens its files with the default app of macOS. There is no global
command: files are always opened in the scope of one service. (A top-level `open_command` of an
older config is ignored.)

## App

One row per service: status, On switch, plist sync, permissions, state. Per service: **Sync**,
**Start**, **Stop**, **Restart**, and tabs Checks / Logs / launchd log / Plist / launchctl /
**Files** (config, plist, logs, script, working directory, each with **Copy** (absolute path to the clipboard), **Open** and **Open in Finder**).

- **On switch** = `enabled` in config: permanent, survives logins.
- **Stop** = unload until Start, Sync or the next login. `KeepAlive` cannot revive it meanwhile.

## CLI

    launchkit status [label] [--raw]    one line per service
    launchkit check [label]             every check, explained; exit 1 on failure
    launchkit sync [labels] [-n] [-y]   regenerate plists, reload what changed (shows the plan first)
    sudo launchkit sync --system        same for domain: system
    launchkit enable|disable <label>    flips `enabled` in config, then loads/unloads
    launchkit start|stop|restart <label>
    launchkit run <label> [--direct]    start a job and wait for its exit code; --direct = in your shell
    launchkit logs <label> [-f] [--launchd]
    launchkit files <label>             the files of a service
    launchkit open <label> [file] [--reveal]
    launchkit simulate login            reload all user services as at login (boot: with sudo)
    launchkit plist <label>             print the generated plist

## Things to know

- Saving from the app or `enable`/`disable` rewrites the YAML: `#` comments are lost (previous file
  is kept as `config.yaml.bak`). Put notes in `description:`.
- launchd spaces starts of one job `ThrottleInterval` (10 s) apart, so a start right after a start pauses.
- `sync` only ever deletes plists carrying the "Generated by LaunchKit" marker. An existing
  hand-written plist with a Label from config is adopted, after a copy to `~/.launchkit/backups/`.
- `sync` loads everything that is enabled, so it also brings back a service you stopped.

## Credits

App icon: drawn by `scripts/make-icon.swift`, no source image.

`Resources/icons/streamline-freehand-color-product-launch-laptop.svg` (kept in the repository, not used by the
app): "product-launch-laptop" from [Streamline Freehand color icons](https://github.com/webalys-hq/streamline-vectors)
by Streamline, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
