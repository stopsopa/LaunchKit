// github edit  : https://github.com/stopsopa/xx/edit/main/templates/xx.ts

// in order to run any xx command with custom export env var:
// (shopt -s expand_aliases; export ENVFILE=.env.ci; xx "docker up")

// 🚀 -
// ✅ -
// ⚙️  -
// 🗑️  -
// 🛑 -
// to call other xx commands from inside any xx command use:
//    shopt -s expand_aliases && source ~/.bashrc
// after that just do:
//   xx <command_name>
const S = "\\";
const GRAY = "\x1b[38;5;244m",
  BLACK = "\x1b[30m",
  RED = "\x1b[31m",
  GREEN = "\x1b[32m",
  YELLOW = "\x1b[33m",
  BLUE = "\x1b[34m",
  MAGENTA = "\x1b[35m",
  CYAN = "\x1b[36m",
  WHITE = "\x1b[37m",
  BOLD = "\x1b[1m",
  REVERSE = "\x1b[7m",
  RESET = "\x1b[0m";

const enter = `printf '\n${GREEN}Press Enter to continue (any other key exits)...${RESET}\n';old=$(stty -g);stty -icanon -echo
IFS= read -r -n1 k 2>/dev/null||IFS= read -r k;stty "$old"
[ -n "$k" ]&&exit 0;`;

const esc = `printf '\n${GREEN}Press any key to continue (Esc to exit)...${RESET}\n';old=$(stty -g);stty -icanon -echo
IFS= read -r -n1 k 2>/dev/null||IFS= read -r k;stty "$old"
[ "$k" = "$(printf '\\033')" ]&&exit 0;`;

type Command = {
  // required. Shell script, written to xx_generated.sh and executed with /bin/bash
  command: string;
  // default: name of the command. Shown under the menu for the selected row
  description?: string;
  // default: false = run straight away
  // true = ask "Run command?" first (XX_CONFIRM=false skips the question)
  confirm?: boolean;
  // default: false = executed with /bin/bash as a separate process
  // true = sourced in the current shell (cd, export, source venv/bin/activate stay after it ends)
  source?: boolean;
  // default: 0. Lower goes first: negative = top, positive = bottom
  // commands with the same order stay in the order of this file
  order?: number;
};

type Commands = Record<string, Command>;

type Ctx = {
  // arguments given after the name of the command: xx <name> [args]
  args: string[];
  // directory xx was called in. The script of the command is executed there,
  // also when this file lives somewhere else (xx --config <path>, XX_CONFIG)
  cwd: string;
  // absolute path of this file
  configPath: string;
  // absolute path of the directory of this file, to reach files living next to it:
  //   command: `/bin/bash "${ctx.configDir}/xx/tool.sh" "\${@}"`
  configDir: string;
};

// quits the running app and waits for it, otherwise "open" would only bring the old build to front.
// Only the window is closed: everything registered in launchd keeps running, that is the point of the app.
const stopApp = `
pkill -x LaunchKit || true
while pgrep -x LaunchKit > /dev/null; do sleep 0.1; done
`;

export default (setup: Commands, ctx: Ctx): Commands => {
  return {
    help: {
      command: `
set -e
cat <<EEE

  🐙 GitHub: $(git ls-remote --get-url origin | awk '{\$1=\$1};1' | tr -d '\\n' | sed -E 's/git@github\\.com:([^/]+)\\/(.+)\\.git/https:\\/\\/github.com\\/\\1\\/\\2/g')

  LaunchKit: run scripts and servers at login / boot through launchd, from one config file (Swift)

  xx run      build + start the app in background, for everyday use
              again: builds, then replaces the running app (never two)
  xx dev      faster debug build, stays in this terminal, ctrl+c quits the app
  xx stop     quit the app (services registered in launchd keep running)
  xx build    only build, not needed before run / dev
  xx cli      the freshly built launchkit CLI, e.g.: xx cli status
  xx install  copy the app to ~/Applications and link launchkit into /usr/local/bin

  usage, config format   : README.md
  design and reasoning   : PLAN.md
  how to release         : RELEASE.md
  built app              : dist/LaunchKit.app
  built cli              : dist/LaunchKit.app/Contents/Resources/launchkit
  config (source of truth): ~/.launchkit/config.yaml
  generated plists       : ~/Library/LaunchAgents  /Library/LaunchDaemons

EEE
`,
      description: `what is this project, links`,
    },
    [`build`]: {
      command: `
set -e
/bin/bash scripts/build-app.sh "\${@}"
`,
      description: `build and sign dist/LaunchKit.app (app + cli), optional argument: release (default) or debug  [scripts/build-app.sh]`,
    },
    [`run`]: {
      command: `
set -e
/bin/bash scripts/build-app.sh
${stopApp}
open dist/LaunchKit.app
`,
      description: `release build, then (re)start the app in the background`,
    },
    [`dev`]: {
      command: `
set -e
/bin/bash scripts/build-app.sh debug
${stopApp}
trap 'pkill -x LaunchKit || true' EXIT
echo "app is running, ctrl+c quits it"
# started with "open", not directly: otherwise macOS would check permissions of the terminal instead of the app
LOG="/dev/null"
if [[ -t 1 ]]; then
  LOG="\$(tty)"
fi
open -W --stdout "\${LOG}" --stderr "\${LOG}" dist/LaunchKit.app
`,
      description: `debug build, run it attached to this terminal (its output is shown here), ctrl+c quits the app`,
    },
    [`stop`]: {
      command: `
set -e
${stopApp}
echo "app is not running"
`,
      description: `quit the app, no matter if started with run or dev. Services in launchd are not touched`,
    },
    [`cli`]: {
      command: `
set -e
CLI="dist/LaunchKit.app/Contents/Resources/launchkit"
if [[ ! -x "\${CLI}" ]]; then
  /bin/bash scripts/build-app.sh
fi
"\${CLI}" "\${@}"
`,
      description: `run the built launchkit CLI with the given arguments, e.g.: xx cli status | xx cli check | xx cli sync -n`,
    },
    [`test`]: {
      command: `
set -e
swift test "\${@}"
`,
      description: `unit tests + integration tests against real launchd (temp dir, user domain only), arguments go to swift test, e.g. --filter ConfigTests`,
    },
    [`test unit`]: {
      command: `
set -e
LAUNCHKIT_SKIP_INTEGRATION=1 swift test "\${@}"
`,
      description: `unit tests only, launchd is not touched (what the pipelines run)`,
    },
    [`package`]: {
      command: `
set -e
/bin/bash scripts/build-app.sh
/bin/bash scripts/package-app.sh
`,
      description: `release build + .dmg and .zip in dist/, the same files as in a GitHub release  [scripts/package-app.sh]`,
    },
    [`install`]: {
      command: `
set -e
/bin/bash scripts/build-app.sh
/bin/bash scripts/install-app.sh
`,
      description: `release build, then copy the app to ~/Applications and link launchkit into /usr/local/bin  [scripts/install-app.sh]`,
      confirm: true,
    },

    ...setup,
  };
};
