#!/usr/bin/env bash
# SRS FR-9 — no-secrets client audit for the puente_railway SDK.
#
# Policy: this package is a typed API client. It must never contain secrets,
# credentials, fee/FX math, or direct vendor calls. This script enforces that
# boundary in these layers:
#
#   1. Appendix-A term PRESENCE is reported for auditability but never fails
#      the build — the SDK legitimately mentions vendor names in doc comments
#      and has a webhook-verifier parameter named `secret`.
#   2. VALUE-SHAPED secrets (things that look like real keys, tokens,
#      connection strings, PEM blocks, or seed phrases) hard-fail with exit 1.
#   3. REPOSITORY HYGIENE hard-fails: a tracked file that .gitignore ignores
#      (build output such as a `.dill` carrying a local machine path), and a
#      local machine path in any scanned file.
#   4. DEPENDENCY ALLOWLIST hard-fails: every runtime dependency in
#      pubspec.yaml must be on ALLOWED_DEPS below. A new runtime dependency
#      ships inside every app that uses the SDK, so adding one is a reviewed
#      change to this file, not a side effect of `dart pub add`.
#   5. FORBIDDEN APIs in lib/ hard-fail: reflection, process spawning, TLS
#      override hooks, dart:io (the SDK must stay web-compatible), and
#      printing headers or tokens.
#
# What is scanned: every file git tracks plus every untracked file that is
# not ignored (so a new file is caught before it is added). Nothing tracked
# is skipped by directory: the old `--exclude-dir=build` hid eight tracked
# build files. Binary files are skipped by grep -I for the pattern checks;
# layer 3 still catches tracked build output by path. Outside a git work
# tree (an exported tarball) every file under the root except .git and
# .dart_tool is scanned.
#
# The scanner excludes only itself: its own pattern definitions would match.
# tool/no_secrets_audit_selftest.sh builds its planted values at run time so
# it passes this scan without an exclusion.
#
# Allowlisted false positives (filters use the exact *quoted* literal so a
# longer real key sharing the prefix is NOT masked):
#   - 'whsec_test_secret'  deterministic HMAC fixture in
#                          test/webhooks/webhook_verifier_test.dart; a
#                          documented test literal, not a credential.
#   - 'sk_live_x'          one-char placeholder in tests asserting that
#                          PuenteConfig plumbs apiKey through and refuses
#                          live keys; real keys are far longer and would
#                          still be caught.
# Known benign term presence (informational layer only, never fails):
#   - `secret` param in lib/src/webhooks/webhook_verifier.dart — the HMAC
#     verifier's *input name*; callers supply the value at runtime.
#   - COLUMN — the Flutter `Column` widget in example/.
#   - ETHERFUSE / BRALE / etc. — vendor names in doc comments and model
#     docs; no URLs or credentials.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT"

# Runtime dependencies the SDK may ship (pubspec.yaml `dependencies:`).
# One line each, with the reason, so a reviewer sees what grows the
# attack surface of every app that uses the SDK.
ALLOWED_DEPS="
http
crypto
equatable
meta
uuid
clock
"
# http      - the HTTP transport.
# crypto    - HMAC-SHA256 for the webhook verifier.
# equatable - value equality for models.
# meta      - annotations (@protected, @visibleForTesting).
# uuid      - idempotency keys.
# clock     - injectable clock for expiry and webhook timestamps.

SELF="tool/no_secrets_audit.sh"

FILE_LIST="$(mktemp)"
trap 'rm -f "$FILE_LIST"' EXIT

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  IN_GIT=1
  git ls-files -z --cached --others --exclude-standard >"$FILE_LIST"
else
  IN_GIT=0
  find . -type d \( -name .git -o -name .dart_tool \) -prune -o -type f \
    -print0 | sed -z 's|^\./||' >"$FILE_LIST"
fi

# Drop the scanner itself and files that no longer exist on disk (deleted
# but still listed in the index).
FILTERED="$(mktemp)"
trap 'rm -f "$FILE_LIST" "$FILTERED"' EXIT
while IFS= read -r -d '' f; do
  [ "$f" = "$SELF" ] && continue
  [ -f "$f" ] || continue
  printf '%s\0' "$f"
done <"$FILE_LIST" >"$FILTERED"
# Every check below greps the files in this list. With no file in it they
# would all "pass" having read nothing, so an empty list is an error.
if [ ! -s "$FILTERED" ]; then
  echo "no_secrets_audit: no file to scan (the file list is empty); not reporting a pass" >&2
  exit 2
fi

scan() { # scan <extra-grep-flags-or-empty> <ERE> -> file:line hits, exits 0
  # shellcheck disable=SC2086  # $1 is intentionally word-split
  xargs -0 -r grep -EIn $1 -e "$2" -- <"$FILTERED" 2>/dev/null || true
}

scan_lib() { # like scan, restricted to lib/
  local libs
  libs="$(mktemp)"
  while IFS= read -r -d '' f; do
    case "$f" in lib/*) printf '%s\0' "$f" ;; esac
  done <"$FILTERED" >"$libs"
  # shellcheck disable=SC2086
  xargs -0 -r grep -EIn $1 -e "$2" -- <"$libs" 2>/dev/null || true
  rm -f "$libs"
}

TERMS="API_KEY PRIVATE_KEY MNEMONIC SECRET TURNKEY COLUMN BRALE ETHERFUSE \
  PAYNEARME POMELO DATABASE_URL SOLANA_RPC"

echo "== SRS Appendix-A term presence (informational — does NOT fail CI) =="
printf '%-14s %s\n' "TERM" "HITS"
for term in $TERMS; do
  count=$( (xargs -0 -r grep -oEIi -e "$term" -- <"$FILTERED" 2>/dev/null \
    || true) | wc -l | tr -d ' ')
  printf '%-14s %s\n' "$term" "$count"
done
echo

FAILURES=0

report() { # report <label> <hits>
  local label="$1" hits="$2"
  hits=$(printf '%s\n' "$hits" | sed '/^$/d')
  if [ -n "$hits" ]; then
    FAILURES=$((FAILURES + 1))
    echo "FAIL [$label]"
    printf '%s\n' "$hits" | sed 's/^/    /'
  else
    echo "ok   [$label]"
  fi
}

check() { # check <label> <extra-grep-flags-or-empty> <ERE> [allow-literal...]
  local label="$1" flags="$2" regex="$3" hits allow
  shift 3
  hits=$(scan "$flags" "$regex")
  # Mask allowlisted literals IN PLACE and re-grep the residue — dropping
  # whole lines would let a real secret hide next to a fixture on the
  # same line.
  if [ "$#" -gt 0 ] && [ -n "$hits" ]; then
    for allow in "$@"; do
      hits=$(printf '%s\n' "$hits" | sed "s|${allow}|ALLOWLISTED|g")
    done
    # shellcheck disable=SC2086
    hits=$(printf '%s\n' "$hits" | grep -EI $flags -- "$regex" || true)
  fi
  report "$label" "$hits"
}

check_lib() { # check_lib <label> <extra-grep-flags-or-empty> <ERE>
  report "$1" "$(scan_lib "$2" "$3")"
}

echo "== Value-shaped secret checks (any hit fails the build) =="

check "stripe-style live key sk_live_*" "" \
  'sk_live_[A-Za-z0-9]+' "'sk_live_x'"
# {2,} (not {2}) so this repo's own sk_testnet_<random> format is caught too.
check "sk_<env>_<16+ chars> API key" "" \
  'sk_[a-z]{2,}_[A-Za-z0-9]{16,}'
# Underscore included in the class so real whsec_ values (and the fixture)
# match; the fixture is then allowlisted by its exact quoted literal.
check "webhook signing secret whsec_*" "" \
  'whsec_[A-Za-z0-9_]{8,}' "'whsec_test_secret'"
check "AWS access key id" "" \
  'AKIA[0-9A-Z]{16}'
check "PEM private key block" "" \
  '-----BEGIN( RSA| EC| OPENSSH| DSA| ENCRYPTED)? PRIVATE KEY-----'
check "Google API key" "" \
  'AIza[0-9A-Za-z_-]{35}'
check "Slack token" "" \
  'xox[baprs]-'
check "GitHub token" "" \
  'gh[pousr]_[A-Za-z0-9]{36,}'
check "postgres connection string" "" \
  'postgres(ql)?://'
# 12+ lowercase 3-8 letter words inside one quoted string ~= a BIP39 seed
# phrase; quoting keeps ordinary prose in docs from tripping this.
check "mnemonic-looking quoted phrase" "" \
  "['\"]([a-z]{3,8} ){11,}[a-z]{3,8}['\"]"
# Any Appendix-A term assigned a non-trivial quoted literal value.
check "Appendix-A term with assigned literal" "-i" \
  "(API_KEY|PRIVATE_KEY|MNEMONIC|SECRET|TURNKEY|COLUMN|BRALE|ETHERFUSE|PAYNEARME|POMELO|DATABASE_URL|SOLANA_RPC)[[:space:]]*[:=][[:space:]]*['\"][A-Za-z0-9_-]{16,}" \
  "'whsec_test_secret'"

echo
echo "== Repository hygiene (any hit fails the build) =="

if [ "$IN_GIT" = 1 ]; then
  # A file .gitignore ignores but git still tracks: it was committed before
  # the ignore rule, or force-added. Build output is the usual case.
  report "tracked file that .gitignore ignores" \
    "$(git ls-files -ci --exclude-standard)"
else
  echo "skip [tracked file that .gitignore ignores] (not a git work tree)"
fi
# A developer's home directory in a shipped file names the machine and the
# person, and usually means build output got committed.
check "local machine path" "" \
  '[A-Za-z]:[\\/]+Users[\\/]+[A-Za-z0-9._-]+|/home/[a-z][a-z0-9_-]*/|/Users/[A-Za-z][A-Za-z0-9._-]*/'

echo
echo "== Dependency allowlist (any hit fails the build) =="

# Top-level keys indented by exactly two spaces under `dependencies:`, up to
# the next unindented line. Comments and blank lines are ignored.
DEPS=$(awk '
  /^dependencies:[[:space:]]*$/ { in_deps = 1; next }
  /^[^[:space:]#]/ { in_deps = 0 }
  in_deps && /^  [A-Za-z0-9_]+:/ {
    name = $1; sub(/:.*/, "", name); print name
  }
' pubspec.yaml)
BAD_DEPS=""
for dep in $DEPS; do
  if ! printf '%s\n' "$ALLOWED_DEPS" | grep -qx -- "$dep"; then
    BAD_DEPS="${BAD_DEPS}pubspec.yaml: runtime dependency '$dep' is not on ALLOWED_DEPS in $SELF
"
  fi
done
report "runtime dependencies are allowlisted" "$BAD_DEPS"

echo
echo "== Forbidden APIs in lib/ (any hit fails the build) =="

check_lib "dart:mirrors (reflection)" "" \
  "import[[:space:]]+['\"]dart:mirrors['\"]"
check_lib "dart:io import (the SDK must stay web-compatible)" "" \
  "import[[:space:]]+['\"]dart:io['\"]"
check_lib "process spawning" "" \
  'Process\.(run|runSync|start)[[:space:]]*\('
check_lib "TLS certificate override" "" \
  'badCertificateCallback'
check_lib "global HTTP override" "" \
  'HttpOverrides'
check_lib "print of headers, tokens or keys" "-i" \
  '(^|[^A-Za-z0-9_])(print|debugPrint)[[:space:]]*\(.*(header|token|authorization|bearer|api_?key|secret|password)'

echo
if [ "$FAILURES" -gt 0 ]; then
  echo "no_secrets_audit: FAILED — $FAILURES check(s) found a problem."
  exit 1
fi
echo "no_secrets_audit: PASS — no secrets, hygiene problems, unlisted dependencies or forbidden APIs."
