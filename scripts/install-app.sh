# Installs the app built by scripts/build-app.sh for everyday use:
#   dist/LaunchKit.app -> ${APPDIR}/LaunchKit.app          (default: ~/Applications)
#   ${BINDIR}/launchkit -> the CLI inside that app          (default: /usr/local/bin)
#
# Nothing else is touched: ~/.launchkit/config.yaml and the plists generated from it stay as
# they are, and the services keep running, because launchd runs them, not this app.
#
# Usage, from any directory, after scripts/build-app.sh:
#   /bin/bash scripts/install-app.sh
#   APPDIR=/Applications BINDIR="${HOME}/bin" /bin/bash scripts/install-app.sh

set -e

_SHELL="$(ps -p $$ -o comm=)"; # bash || sh || zsh
_SHELL="$(basename "${_SHELL//-/}")"
case ${_SHELL} in
  zsh)
    _DIR="$( cd "$( dirname "${(%):-%x}" )" && pwd -P )"
    ;;
  sh)
    _DIR="$( cd "$( dirname "${0}" )" && pwd -P )"
    ;;
  *)
    _DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd -P )"
    ;;
esac
_ROOT="$(cd "${_DIR}/.." && pwd)"

APP="${_ROOT}/dist/LaunchKit.app"
if [[ ! -d "${APP}" ]]; then
  echo "${0} error: run scripts/build-app.sh first, APP=>${APP}<" >&2
  exit 1
fi

APPDIR="${APPDIR:-${HOME}/Applications}"
BINDIR="${BINDIR:-/usr/local/bin}"

mkdir -p "${APPDIR}"
rm -rf "${APPDIR}/LaunchKit.app"
ditto "${APP}" "${APPDIR}/LaunchKit.app"

CLI="${APPDIR}/LaunchKit.app/Contents/Resources/launchkit"
if [[ -w "${BINDIR}" ]]; then
  ln -sf "${CLI}" "${BINDIR}/launchkit"
  echo "Linked ${BINDIR}/launchkit"
else
  cat <<EEE
${0} warning: BINDIR=>${BINDIR}< is not writable, the CLI was not linked. Do it yourself:
  sudo ln -sf "${CLI}" "${BINDIR}/launchkit"
EEE
fi

echo "Installed ${APPDIR}/LaunchKit.app"
