# Packs dist/LaunchKit.app into the two files attached to a release:
#   dist/LaunchKit-<version>-arm64.dmg   (with a shortcut to /Applications and README.txt, which
#                                         says to run xattr: the app is not signed by Apple, so
#                                         without it macOS refuses to open it)
#   dist/LaunchKit-<version>-arm64.zip
#
# Usage, from any directory, after scripts/build-app.sh:
#   /bin/bash scripts/package-app.sh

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

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${APP}/Contents/Info.plist")"
NAME="${_ROOT}/dist/LaunchKit-${VERSION}-arm64"

STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE}"' EXIT
ditto "${APP}" "${STAGE}/LaunchKit.app"
ln -s /Applications "${STAGE}/Applications"
cat <<EEE > "${STAGE}/README.txt"
LaunchKit ${VERSION}

1. Drag LaunchKit to Applications.

2. Run this once in Terminal, otherwise macOS refuses to open the app
   (it is not signed with an Apple certificate):

   xattr -cr "/Applications/LaunchKit.app"

3. Optional, the command line tool:

   sudo ln -sf "/Applications/LaunchKit.app/Contents/Resources/launchkit" /usr/local/bin/launchkit

4. Open LaunchKit. Your services are defined in ~/.launchkit/config.yaml

After every update repeat step 2.

https://github.com/stopsopa/LaunchKit
EEE

rm -f "${NAME}.dmg" "${NAME}.zip"
hdiutil create -quiet -volname "LaunchKit" -srcfolder "${STAGE}" -format UDZO "${NAME}.dmg"
ditto -c -k --keepParent "${APP}" "${NAME}.zip"

cat <<EEE
Packed:
  ${NAME}.dmg
  ${NAME}.zip
EEE
