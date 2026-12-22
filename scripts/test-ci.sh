# Runs the tests in a pipeline with a time limit, and says what hangs when the limit is reached.
#
# Why: on the runner of GitHub "swift test" once never ended (it passed locally). Its output is lost
# when the job is cancelled, and a job without a limit runs for 6 hours, so the runs looked stuck and
# nothing said which test was the reason. This script:
#   1. builds the tests (no limit, the build is slow on a cold runner)
#   2. runs them one by one, so the last "started" line in the log is the test which hangs
#   3. after TEST_TIMEOUT seconds: prints the call stacks of the test processes (tool "sample"),
#      stops them and ends with exit code 1
#
# Usage, from any directory:
#   /bin/bash scripts/test-ci.sh                    # limit of 180 seconds
#   TEST_TIMEOUT=60 /bin/bash scripts/test-ci.sh    # another limit
#
# Locally plain "swift test" (xx test) is enough, this script is for the workflows.
#
# The integration tests register throwaway jobs in the real launchd of the logged in user
# (domain gui/<uid>). A runner is not guaranteed to have that domain, so they are skipped here
# unless asked for: LAUNCHKIT_SKIP_INTEGRATION= /bin/bash scripts/test-ci.sh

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

TEST_TIMEOUT="${TEST_TIMEOUT:-180}"

# Prints the ids of all processes started by process ${1}, directly or not (the deepest last).
# Only these are inspected and stopped: a search by name could hit a process of somebody else.
descendants() {
  local CHILD
  while IFS="\n" read -r CHILD; do
    if [[ -n "${CHILD}" ]]; then
      echo "${CHILD}"
      descendants "${CHILD}"
    fi
  done <<< "$(pgrep -P "${1}" || true)"
}

cd "${_ROOT}"

export LAUNCHKIT_SKIP_INTEGRATION="${LAUNCHKIT_SKIP_INTEGRATION-1}"
if [[ -z "${LAUNCHKIT_SKIP_INTEGRATION}" ]]; then
  unset LAUNCHKIT_SKIP_INTEGRATION
fi

swift build --build-tests

swift test --skip-build --no-parallel &
TEST_PID="${!}"

WAITED=0
while kill -0 "${TEST_PID}" 2> /dev/null; do
  if [[ "${WAITED}" -ge "${TEST_TIMEOUT}" ]]; then
    cat <<EEE

${0} error: the tests didn't end in TEST_TIMEOUT=>${TEST_TIMEOUT}< seconds.
The last test "started" above without "passed" or "failed" is the one which hangs.
Call stacks of the test processes follow.

EEE
    while IFS="\n" read -r PID; do
      if [[ -n "${PID}" ]]; then
        echo "---- sample of process ${PID}: $(ps -p "${PID}" -o command= | cut -c1-200)"
        sample "${PID}" 3 2>&1 | head -n 250 || true
        kill -9 "${PID}" 2> /dev/null || true
      fi
    done <<< "$(descendants "${TEST_PID}")"
    kill -9 "${TEST_PID}" 2> /dev/null || true
    exit 1
  fi
  sleep 5
  WAITED="$((WAITED + 5))"
done

wait "${TEST_PID}"
