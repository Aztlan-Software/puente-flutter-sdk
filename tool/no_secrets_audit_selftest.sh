#!/usr/bin/env bash
# Self-test for tool/no_secrets_audit.sh.
#
# A scanner that never fires looks exactly like a clean repository, so this
# script proves each check still fires. It copies the tracked files into a
# throwaway git repository, confirms the clean copy PASSES, then plants one
# bad shape per case in a fresh copy and expects the audit to FAIL with that
# check's label.
#
# Every planted value is assembled at run time from pieces ("sk_""live_")
# so this file itself passes the audit with no exclusion. The values are
# fake and exist only inside the temporary directory.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
AUDIT="$REPO/tool/no_secrets_audit.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

BASE="$WORK/base"
mkdir -p "$BASE"
(cd "$REPO" && git ls-files -z | while IFS= read -r -d '' f; do
  [ -f "$f" ] || continue
  mkdir -p "$BASE/$(dirname "$f")"
  cp "$f" "$BASE/$f"
done)
# The audit under test is the working copy, even before it is committed.
mkdir -p "$BASE/tool"
cp "$AUDIT" "$BASE/tool/no_secrets_audit.sh"
# autocrlf off: the copy is a scratch repository, and the conversion
# warnings would bury the results.
GIT() { git -c core.autocrlf=false -c core.safecrlf=false "$@"; }
GIT -C "$BASE" init -q
GIT -C "$BASE" add -A

PASSED=0
FAILED=0

run_audit() { # run_audit <dir> -> sets OUT and RC
  set +e
  OUT="$(bash "$1/tool/no_secrets_audit.sh" "$1" 2>&1)"
  RC=$?
  set -e
}

# Baseline: the untouched copy must pass, or every "expected failure" below
# would be meaningless.
run_audit "$BASE"
if [ "$RC" -ne 0 ]; then
  echo "SELFTEST FAIL [baseline copy should pass but exited $RC]"
  printf '%s\n' "$OUT" | sed 's/^/    /'
  exit 1
fi
echo "ok   [baseline copy passes]"

N=0
new_case() { # new_case -> sets d to a fresh copy's path (no subshell, so N
  # really increments and every case gets its own directory)
  N=$((N + 1))
  d="$WORK/case$N"
  cp -a "$BASE" "$d"
}

expect_fail() { # expect_fail <name> <dir> <label-substring>
  local name="$1" dir="$2" label="$3"
  run_audit "$dir"
  if [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -qF "FAIL [$label"; then
    PASSED=$((PASSED + 1))
    echo "ok   [$name] caught by [$label]"
  else
    FAILED=$((FAILED + 1))
    echo "SELFTEST FAIL [$name] expected FAIL [$label...] (exit $RC)"
    printf '%s\n' "$OUT" | grep -E 'FAIL|PASS' | sed 's/^/    /'
  fi
}

plant() { # plant <dir> <relative-file> <line> ; appends and stages the file
  local dir="$1" file="$2" line="$3"
  mkdir -p "$dir/$(dirname "$file")"
  printf '%s\n' "$line" >>"$dir/$file"
  GIT -C "$dir" add -f -- "$file"
}

# Fake values, assembled so no complete one appears in this file.
LIVE_KEY="sk_""live_""Zq8Lw2Xv5Nb7Mc1Rt4Yp"
TESTNET_KEY="sk_""testnet_""Zq8Lw2Xv5Nb7Mc1Rt4Yp"
WHSEC="whsec""_Zq8Lw2Xv5Nb7Mc1Rt4Yp"
AWS="AKI""AZQ8LW2XV5NB7MC1R"
PEM_HEAD="-----BEGIN ""PRIVATE KEY-----"
WIN_PATH="C:""\\Users\\someone\\projects\\puente\\build"
POSIX_HOME="/ho""me/someone/projects/puente"

new_case; plant "$d" lib/src/planted.dart "const k = '$LIVE_KEY';"
expect_fail "live key in lib/" "$d" "stripe-style live key"

new_case; plant "$d" test/planted_test.dart "const k = '$TESTNET_KEY';"
expect_fail "testnet key in test/" "$d" "sk_<env>_<16+ chars> API key"

new_case; plant "$d" docs/planted.md "secret: $WHSEC"
expect_fail "webhook secret in docs/" "$d" "webhook signing secret"

new_case; plant "$d" example/lib/planted.dart "// $AWS"
expect_fail "AWS key in example/" "$d" "AWS access key id"

new_case; plant "$d" tool/planted.pem "$PEM_HEAD"
expect_fail "PEM block in tool/" "$d" "PEM private key block"

# The case the old audit missed: tracked build output.
new_case; plant "$d" build/planted/output.json '{"note":"build output"}'
expect_fail "tracked file under ignored build/" "$d" \
  "tracked file that .gitignore ignores"

new_case; plant "$d" build/planted.dill.track.dill "$LIVE_KEY"
expect_fail "secret inside tracked build/ (no exclude-dir)" "$d" \
  "stripe-style live key"

new_case; plant "$d" docs/planted.txt "file:///$WIN_PATH/app.dill"
expect_fail "Windows home path" "$d" "local machine path"

new_case; plant "$d" docs/planted2.txt "$POSIX_HOME/app.dill"
expect_fail "POSIX home path" "$d" "local machine path"

# An untracked, not-ignored file is scanned too (caught before `git add`).
new_case; printf '%s\n' "const k = '$LIVE_KEY';" >"$d/lib/untracked.dart"
expect_fail "untracked new file" "$d" "stripe-style live key"

new_case
awk '{ print } /^dependencies:/ { print "  left_pad_dart: ^1.0.0" }' \
  "$d/pubspec.yaml" >"$d/pubspec.tmp" && mv "$d/pubspec.tmp" "$d/pubspec.yaml"
GIT -C "$d" add pubspec.yaml
expect_fail "unlisted runtime dependency" "$d" \
  "runtime dependencies are allowlisted"

new_case; plant "$d" lib/src/planted.dart "import 'dart:""mirrors';"
expect_fail "dart:mirrors in lib/" "$d" "dart:mirrors"

new_case; plant "$d" lib/src/planted.dart "import 'dart:""io';"
expect_fail "dart:io in lib/" "$d" "dart:io import"

new_case; plant "$d" lib/src/planted.dart "  Process"".run('sh', []);"
expect_fail "Process.run in lib/" "$d" "process spawning"

new_case
plant "$d" lib/src/planted.dart "  c.badCertificate""Callback = (a, b, c) => true;"
expect_fail "badCertificateCallback in lib/" "$d" "TLS certificate override"

new_case; plant "$d" lib/src/planted.dart "  Http""Overrides.global = null;"
expect_fail "HttpOverrides in lib/" "$d" "global HTTP override"

new_case; plant "$d" lib/src/planted.dart "  print""(request.headers);"
expect_fail "print of headers in lib/" "$d" "print of headers, tokens or keys"

new_case; plant "$d" lib/src/planted.dart "  debugPrint""('token: \$token');"
expect_fail "debugPrint of a token in lib/" "$d" \
  "print of headers, tokens or keys"

echo
echo "no_secrets_audit_selftest: $PASSED caught, $FAILED missed"
if [ "$FAILED" -gt 0 ]; then
  exit 1
fi
