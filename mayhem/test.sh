#!/usr/bin/env bash
#
# mayhem/test.sh — RUN FastPFOR's OWN upstream test suites (built by build.sh) and emit CTRF.
#
# Two upstream behavioral oracles, both built from real upstream sources (NOT authored here):
#   1) unit              (src/unit.cpp)       — encodes then decodes synthetic integer arrays for
#                                               EVERY codec across all bit-widths and assert()s the
#                                               recovered array equals the original; prints the marker
#                                               "testing...ok. Your code is good." only AFTER all
#                                               asserts hold.
#   2) FastPFOR_unittest (unittest/*.cpp)     — upstream's GoogleTest suite; prints the standard
#                                               "[  PASSED  ] N tests." / "[  FAILED  ]" summary.
#
# Oracle is on the OUTPUT, not the exit code: a PATCH that neuters the program to _exit(0)
# (functional collapse, or the gate's sabotage check) produces rc=0 but emits NO success marker, and
# a wrong decoded value aborts `unit` (assert) / fails a gtest case before/within the summary. CTRF
# counts are PARSED from the runners' real output — never hardcoded.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
cd "$SRC"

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

BT="$SRC/build-tests"
UNIT="$BT/unit"
GTEST="$BT/FastPFOR_unittest"

passed=0; failed=0

# ---- Suite 1: unit (known-answer roundtrip; OUTPUT-marker oracle) ----
if [ ! -x "$UNIT" ]; then
  echo "unit binary not found at $UNIT — build.sh did not build it" >&2
  emit_ctrf "fastpfor" 0 1
  exit 1
fi
echo "=== running upstream 'unit' (src/unit.cpp) ==="
unit_out="$("$UNIT" 2>&1)"; unit_rc=$?
# Print a trimmed tail (the suite is verbose) plus the verdict line.
printf '%s\n' "$unit_out" | tail -3
if [ "$unit_rc" -eq 0 ] && printf '%s\n' "$unit_out" | grep -q "testing...ok. Your code is good."; then
  echo "[unit] PASS"
  passed=$(( passed + 1 ))
else
  echo "[unit] FAIL (rc=$unit_rc, success marker absent)" >&2
  failed=$(( failed + 1 ))
fi

# ---- Suite 2: FastPFOR_unittest (GoogleTest; parse the summary) ----
if [ ! -x "$GTEST" ]; then
  echo "FastPFOR_unittest binary not found at $GTEST — build.sh did not build it" >&2
  emit_ctrf "fastpfor" "$passed" $(( failed + 1 ))
  exit 1
fi
echo "=== running upstream GoogleTest suite (unittest/) ==="
gt_out="$("$GTEST" 2>&1)"; gt_rc=$?
printf '%s\n' "$gt_out" | grep -E '^\[|tests? from|PASSED|FAILED' | tail -20
# Parse counts from GoogleTest's own summary lines.
gt_total="$(printf '%s\n' "$gt_out" | sed -n 's/^\[==========\] \([0-9]\+\) test.* ran.*/\1/p' | tail -1)"
gt_passed="$(printf '%s\n' "$gt_out" | sed -n 's/^\[  PASSED  \] \([0-9]\+\) test.*/\1/p' | tail -1)"
gt_failed="$(printf '%s\n' "$gt_out" | sed -n 's/^\[  FAILED  \] \([0-9]\+\) test.*/\1/p' | tail -1)"
gt_total="${gt_total:-0}"; gt_passed="${gt_passed:-0}"; gt_failed="${gt_failed:-0}"
# If gtest ran but reported no PASSED summary (crash/abort mid-run), treat as all-failed.
if [ "$gt_total" -gt 0 ] && [ "$gt_passed" -eq 0 ] && [ "$gt_failed" -eq 0 ]; then
  gt_failed="$gt_total"
fi
# A clean run must exit 0, report >0 tests, and have zero failures.
if [ "$gt_rc" -eq 0 ] && [ "$gt_total" -gt 0 ] && [ "$gt_failed" -eq 0 ]; then
  echo "[gtest] PASS ($gt_passed/$gt_total)"
  passed=$(( passed + gt_passed ))
else
  echo "[gtest] FAIL (rc=$gt_rc total=$gt_total passed=$gt_passed failed=$gt_failed)" >&2
  passed=$(( passed + gt_passed ))
  # ensure at least one failure recorded when the suite did not cleanly pass
  add_fail="$gt_failed"; [ "$gt_rc" -ne 0 ] && [ "$add_fail" -eq 0 ] && add_fail=1
  failed=$(( failed + add_fail ))
fi

emit_ctrf "fastpfor-unit+gtest" "$passed" "$failed"
