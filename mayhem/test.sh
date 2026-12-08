#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Known-answer tests against upstream's own engine build (src/pikafish, built by build.sh with
# upstream's Makefile and NORMAL flags). Each case sends UCI commands on stdin and checks the
# engine's answer: Xiangqi perft counts, FEN round-trips, legal-move search output, and the
# engine rejecting a malformed FEN. stdin EOF means `quit`, which stops a search, so a search
# script ends with `ucinewgame`: it waits for the search to finish first.
BIN="$SRC/src/pikafish"
[ -x "$BIN" ] || { echo "missing $BIN — mayhem/build.sh did not build it" >&2; emit_ctrf pikafish-uci 0 1; exit 1; }

pass=0 fail=0
# check <name> <expected substring (grep -F)> <uci script>
check() {
  local name="$1" want="$2" script="$3" out
  out=$(cd "$SRC/src" && printf '%b' "$script" | timeout 120 "$BIN" 2>&1) || true
  if printf '%s\n' "$out" | grep -qF -- "$want"; then
    pass=$((pass + 1)); echo "PASS $name"
  else
    fail=$((fail + 1)); echo "FAIL $name: expected '$want'"; printf '%s\n' "$out" | tail -5
  fi
}

START="rnbakabnr/9/1c5c1/p1p1p1p1p/9/9/P1P1P1P1P/1C5C1/9/RNBAKABNR w - - 0 1"
check perft-startpos-1 "Nodes searched: 44"      'position startpos\ngo perft 1\n'
check perft-startpos-2 "Nodes searched: 1920"    'position startpos\ngo perft 2\n'
check perft-startpos-3 "Nodes searched: 79666"   'position startpos\ngo perft 3\n'
check perft-startpos-4 "Nodes searched: 3290240" 'position startpos\ngo perft 4\n'
check fen-roundtrip    "Fen: $START"              "position fen $START\nd\n"
check moves-fen        "Fen: rnbakabnr/9/1c5c1/p1p1p1p1p/9/9/P1P1P1P1P/1C2C4/9/RNBAKABNR b" 'position startpos moves h2e2\nd\n'
check search-bestmove  "bestmove "                'position startpos\ngo depth 6\nucinewgame\n'
check search-depth     "info depth 6 "            'position startpos\ngo depth 6\nucinewgame\n'
check eval-trace       "NNUE evaluation"          'position startpos\neval\n'
check bad-fen-rejected "CRITICAL ERROR"           'position fen xyz\n'

emit_ctrf pikafish-uci "$pass" "$fail" 0
