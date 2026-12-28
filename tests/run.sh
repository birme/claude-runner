#!/usr/bin/env bash
# Tests for token-refresh.sh, gh-shim.sh and the git credential helper.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d)
FAILS=0
PASSES=0
trap '[ -n "${STUB_PID:-}" ] && kill "${STUB_PID}" 2>/dev/null; rm -rf "${TMP}"' EXIT

ok()   { PASSES=$((PASSES+1)); echo "ok   - $1"; }
fail() { FAILS=$((FAILS+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

start_stub() {
  [ -n "${STUB_PID:-}" ] && kill "${STUB_PID}" 2>/dev/null
  STUB_MODE="$1" node "${ROOT}/tests/stub-server.js" > "${TMP}/port" &
  STUB_PID=$!
  disown
  for _ in $(seq 1 50); do [ -s "${TMP}/port" ] && break; sleep 0.1; done
  PORT=$(cat "${TMP}/port")
  export DEPLOY_MANAGER_URL="http://127.0.0.1:${PORT}"
}

export TASK_ID=task1 RUN_ID=run1 TENANT_ID=tenant1 GIT_TOKEN_REFRESH=nonce-123
export GIT_TOKEN_FILE="${TMP}/token"

# --- token-refresh.sh -------------------------------------------------
start_stub ok
printf 'ghs_OLDTOKEN' > "${GIT_TOKEN_FILE}"
OUT=$("${ROOT}/scripts/token-refresh.sh" --once 2>&1); RC=$?
check "refresh success exits 0" '[ ${RC} -eq 0 ]'
check "refresh writes new token" '[ "$(cat "${GIT_TOKEN_FILE}")" = "ghs_FRESHTOKEN" ]'
check "token file is 0600" '[ "$(stat -c %a "${GIT_TOKEN_FILE}" 2>/dev/null || stat -f %Lp "${GIT_TOKEN_FILE}")" = "600" ]'
check "log has no token (success)" '! echo "${OUT}" | grep -q "ghs_"'

start_stub 500
printf 'ghs_OLDTOKEN' > "${GIT_TOKEN_FILE}"
OUT=$("${ROOT}/scripts/token-refresh.sh" --once 2>&1); RC=$?
check "refresh failure exits 1" '[ ${RC} -eq 1 ]'
check "refresh failure keeps old token" '[ "$(cat "${GIT_TOKEN_FILE}")" = "ghs_OLDTOKEN" ]'
check "refresh failure is logged" 'echo "${OUT}" | grep -q "refresh failed"'
check "log has no token (failure)" '! echo "${OUT}" | grep -q "ghs_"'

start_stub 401
OUT=$("${ROOT}/scripts/token-refresh.sh" --once 2>&1); RC=$?
check "401 stops refreshing (exit 2), old token kept" '[ ${RC} -eq 2 ] && [ "$(cat "${GIT_TOKEN_FILE}")" = "ghs_OLDTOKEN" ]'

start_stub inactive
OUT=$("${ROOT}/scripts/token-refresh.sh" --once 2>&1); RC=$?
check "409 run no longer active stops refreshing" '[ ${RC} -eq 2 ]'

kill ${STUB_PID} 2>/dev/null; sleep 0.2
OUT=$("${ROOT}/scripts/token-refresh.sh" --once 2>&1); RC=$?
check "unreachable endpoint is a failure, old token kept" '[ ${RC} -eq 1 ] && [ "$(cat "${GIT_TOKEN_FILE}")" = "ghs_OLDTOKEN" ]'

# loop mode stops on 401 without hanging
start_stub 401
OUT=$(TOKEN_REFRESH_INTERVAL=0 "${ROOT}/scripts/token-refresh.sh" 2>&1); RC=$?
check "loop exits cleanly after 401" '[ ${RC} -eq 0 ]'

# --- gh shim ----------------------------------------------------------
printf '#!/bin/sh\necho "GH_TOKEN=${GH_TOKEN:-<unset>}"\n' > "${TMP}/fakegh"; chmod +x "${TMP}/fakegh"
export REAL_GH="${TMP}/fakegh"
printf 'ghs_FILETOKEN' > "${GIT_TOKEN_FILE}"

OUT=$(GH_TOKEN=pat_PARAMSTORE GH_TOKEN_SOURCE=paramstore sh "${ROOT}/scripts/gh-shim.sh")
check "(a) paramstore GH_TOKEN + connection -> gh sees paramstore value" '[ "${OUT}" = "GH_TOKEN=pat_PARAMSTORE" ]'

OUT=$(env -u GH_TOKEN -u GH_TOKEN_SOURCE sh "${ROOT}/scripts/gh-shim.sh")
check "(b) no paramstore GH_TOKEN + connection -> gh sees file value" '[ "${OUT}" = "GH_TOKEN=ghs_FILETOKEN" ]'

OUT=$(env -u GH_TOKEN -u GH_TOKEN_SOURCE -u GIT_TOKEN_FILE sh "${ROOT}/scripts/gh-shim.sh")
check "(c) neither -> gh environment untouched" '[ "${OUT}" = "GH_TOKEN=<unset>" ]'
OUT=$(GH_TOKEN=preset env -u GH_TOKEN_SOURCE -u GIT_TOKEN_FILE sh "${ROOT}/scripts/gh-shim.sh")
check "(c) neither, preset GH_TOKEN passes through" '[ "${OUT}" = "GH_TOKEN=preset" ]'

# --- credential helper (extracted from entrypoint) ----------------------
sed -n "/<< 'CRED_EOF'/,/^CRED_EOF/p" "${ROOT}/scripts/entrypoint.sh" | sed '1d;$d' > "${TMP}/helper"
chmod +x "${TMP}/helper"
OUT=$(GIT_TOKEN=static_TOKEN GIT_TOKEN_FILE="${GIT_TOKEN_FILE}" "${TMP}/helper" get)
check "helper prefers token file" 'echo "${OUT}" | grep -qx "password=ghs_FILETOKEN"'
OUT=$(GIT_TOKEN=static_TOKEN GIT_TOKEN_FILE="${TMP}/missing" "${TMP}/helper" get)
check "helper falls back to GIT_TOKEN" 'echo "${OUT}" | grep -qx "password=static_TOKEN"'
OUT=$(env -u GIT_TOKEN_FILE GIT_TOKEN=static_TOKEN "${TMP}/helper" get)
check "helper without refresh behaves as before" '[ "${OUT}" = "$(printf "username=x\npassword=static_TOKEN")" ]'

# --- no token in git config / remote URL / logs ----------------------------
export HOME="${TMP}/home"; mkdir -p "${HOME}"
git config --global credential.helper "${TMP}/helper"
git init -q "${TMP}/repo" && git -C "${TMP}/repo" remote add origin https://github.com/acme/a.git
CFG="$(git config --global --list; cat "${TMP}/repo/.git/config"; git -C "${TMP}/repo" remote -v)"
check "no token in git config or remote URL" '! echo "${CFG}" | grep -qE "ghs_|static_TOKEN"'
check "entrypoint never embeds a token in URL/insteadOf" '! grep -v "^ *#" "${ROOT}/scripts/entrypoint.sh" | grep -qE "x-access-token|insteadOf|://[^ ]*\$\{?GIT_TOKEN"'

# --- Claude Code CLI version pin and banner ------------------------------
MIN_CLAUDE_VERSION="2.1.345"
# numeric semver compare: returns 0 when $1 >= $2
semver_ge() {
  local IFS=. a b i
  read -ra a <<< "$1"; read -ra b <<< "$2"
  for i in 0 1 2; do
    if (( 10#${a[i]:-0} > 10#${b[i]:-0} )); then return 0; fi
    if (( 10#${a[i]:-0} < 10#${b[i]:-0} )); then return 1; fi
  done
  return 0
}
check "semver gate: equal version passes" 'semver_ge 2.1.345 "${MIN_CLAUDE_VERSION}"'
check "semver gate: newer patch passes (numeric, 2.1.1000 > 2.1.345)" 'semver_ge 2.1.1000 "${MIN_CLAUDE_VERSION}"'
check "semver gate: newer minor passes" 'semver_ge 2.2.0 "${MIN_CLAUDE_VERSION}"'
check "semver gate: older patch fails" '! semver_ge 2.1.344 "${MIN_CLAUDE_VERSION}"'
check "semver gate: older minor fails" '! semver_ge 2.0.999 "${MIN_CLAUDE_VERSION}"'

PINNED=$(sed -n 's/^ARG CLAUDE_CODE_VERSION=\([0-9][0-9.]*\)$/\1/p' "${ROOT}/Dockerfile")
check "Dockerfile pins an explicit CLAUDE_CODE_VERSION" '[ -n "${PINNED}" ]'
check "Dockerfile pinned version >= ${MIN_CLAUDE_VERSION}" 'semver_ge "${PINNED}" "${MIN_CLAUDE_VERSION}"'
check "Dockerfile installs the pinned version" 'grep -q "npm install -g @anthropic-ai/claude-code@\${CLAUDE_CODE_VERSION}" "${ROOT}/Dockerfile"'

# Stub claude: prints a version, honours STUB_CLAUDE_VERSION
mkdir -p "${TMP}/bin"
printf '#!/bin/sh\n[ "$1" = "--version" ] && echo "${STUB_CLAUDE_VERSION:-2.1.353} (Claude Code)"\n' > "${TMP}/bin/claude"
chmod +x "${TMP}/bin/claude"
OUT=$(PATH="${TMP}/bin:${PATH}" claude --version)
check "stub claude version passes the gate" 'semver_ge "${OUT%% *}" "${MIN_CLAUDE_VERSION}"'
OUT=$(STUB_CLAUDE_VERSION=2.1.300 PATH="${TMP}/bin:${PATH}" claude --version)
check "stub claude older than minimum fails the gate" '! semver_ge "${OUT%% *}" "${MIN_CLAUDE_VERSION}"'

# Entrypoint banner (stops at env validation, before any clone or model call)
if [ "$(id -u)" != "0" ]; then
  OUT=$(env -i PATH="${TMP}/bin:${PATH}" HOME="${TMP}" bash "${ROOT}/scripts/entrypoint.sh" 2>&1)
  check "entrypoint prints the Claude Code version after the banner" 'echo "${OUT}" | sed -n 1,3p | grep -qx "Claude Code: 2.1.353 (Claude Code)"'
  OUT=$(env -i PATH="/usr/bin:/bin" HOME="${TMP}" bash "${ROOT}/scripts/entrypoint.sh" 2>&1)
  check "entrypoint still runs when claude --version fails" 'echo "${OUT}" | grep -q "ERROR: Either ANTHROPIC_API_KEY"'
fi

# --- prompt must not be consumed by variadic flags (#20) ----------------
# Run the real entrypoint with /usercontent redirected into TMP, stub git and a
# claude stub that records its argv one argument per line.
mkdir -p "${TMP}/argvbin" "${TMP}/uc"
sed -e "s#/usercontent#${TMP}/uc#g" -e "s#/runner/#${ROOT}/scripts/#g" "${ROOT}/scripts/entrypoint.sh" > "${TMP}/entrypoint-under-test.sh"
printf '#!/bin/sh\nexit 0\n' > "${TMP}/argvbin/git"
printf '#!/bin/sh\n[ "$1" = "--version" ] && { echo "2.1.353 (Claude Code)"; exit 0; }\nprintf "%%s\\n" "$@" > "${ARGV_OUT}"\n' > "${TMP}/argvbin/claude"
chmod +x "${TMP}/argvbin/git" "${TMP}/argvbin/claude"
run_entry() { # args: extra env assignments; PROMPT comes from $P
  rm -f "${TMP}/argv"
  env -i PATH="${TMP}/argvbin:/usr/bin:/bin:$(dirname "$(command -v node)")" HOME="${TMP}/home" ARGV_OUT="${TMP}/argv" \
    ANTHROPIC_API_KEY=x SOURCE_URL=https://example.invalid/r.git PROMPT="${P}" VERBOSE=0 "$@" \
    bash "${TMP}/entrypoint-under-test.sh" >/dev/null 2>&1
}
# the prompt must be the tail of argv, directly preceded by the "--" separator
prompt_ok() { local n; n=$(printf '%s\n' "$1" | wc -l); [ "$(tail -n $((n+1)) "${TMP}/argv")" = "$(printf '%s\n%s' -- "$1")" ]; }
if [ "$(id -u)" != "0" ]; then
  P="hello world"
  run_entry ALLOWEDTOOLS="Bash,Read,Write"
  check "ALLOWEDTOOLS: prompt follows -- and is not a tool value" 'grep -qx -- "--allowedTools" "${TMP}/argv" && prompt_ok "hello world"'
  run_entry DISALLOWEDTOOLS="Bash,Edit"
  check "DISALLOWEDTOOLS: prompt follows -- and is not a tool value" 'grep -qx -- "--disallowedTools" "${TMP}/argv" && prompt_ok "hello world"'
  run_entry ALLOWEDTOOLS="Bash,Read" DISALLOWEDTOOLS="Edit"
  check "both set: prompt follows --" 'prompt_ok "hello world"'
  run_entry
  check "neither set: argv unchanged (no --)" '[ "$(cat "${TMP}/argv")" = "$(printf "%s\n" --print --dangerously-skip-permissions "hello world")" ]'
  P=$'-rf "quoted" it'"'"'s\nsecond line'
  run_entry ALLOWEDTOOLS="Bash"
  check "awkward prompt (dash, quotes, newline) arrives intact" 'prompt_ok "${P}"'
fi

# --- no credential in the runner's output ---------------------------------
check "mask tests pass" 'bash "${ROOT}/tests/mask.sh"'

echo ""
echo "${PASSES} passed, ${FAILS} failed"
[ ${FAILS} -eq 0 ]
