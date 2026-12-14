#!/usr/bin/env bash
# inside the worker image: .probe/inside.sh MODE OUT PATTERN...   (modelled on Simple's .github/ci/test.sh)
set -uo pipefail
mode="$1" out="$2"
shift 2
flags=(--target-platforms "toolchains//:linux_$mode" --console simple)
[ ! -e .probe-nocache ] || flags+=(--config-file .github/ci/local.buckconfig)
b=gate/tools/buck2
code=0
: > "$out.actions"
: > "$out.phases"
actions() { $b log show 2> /dev/null | grep '"SpanEnd".*"ActionExecution"' >> "$out.actions" || true; }
phase() { echo "PHASE $1 start $(date +%s)" >> "$out.phases"; }
done_phase() { echo "PHASE $1 end $(date +%s) exit $2" >> "$out.phases"; }
summary() { grep -E 'Commands:|Cache hits:|Network:|Time elapsed|BUILD (SUCCEEDED|FAILED)|Uploaded|Remote' "$1" | tail -n 12 | sed "s/^/[$2] /"; }
if [ -e .probe-smoke ]; then
  for round in 1 2; do
    phase "smoke$round"
    $b build "${flags[@]}" --skip-incompatible-targets "$@" > /dev/null 2> "$out.smoke$round.err"; rc=$?
    done_phase "smoke$round" $rc
    tail -n 25 "$out.smoke$round.err"
    actions
    $b kill > /dev/null 2>&1 || true
    $b clean 2>&1 | tail -n 2 || true
    rm -rf buck-out
  done
  exit 0
fi
phase analysis
mapfile -t builds < <($b cquery "set($*)" "${flags[@]}" 2> "$out.cquery.err" | sed -E 's/ \(.*//' | grep -v '_results$')
done_phase analysis $?
echo "targets to build (not results): ${#builds[@]}"
phase build
if [ "${#builds[@]}" -gt 0 ]; then
  $b build "${flags[@]}" --skip-incompatible-targets "${builds[@]}" > /dev/null 2> "$out.build.err" || code=$?
  if [ "$code" != 0 ]; then
    echo "RETRY build after exit $code" | tee -a "$out.phases"; summary "$out.build.err" build-attempt1; cp "$out.build.err" "$out.build1.err"; actions
    code=0; $b build "${flags[@]}" --skip-incompatible-targets "${builds[@]}" > /dev/null 2> "$out.build.err" || code=$?
  fi
  done_phase build $code
  summary "$out.build.err" build
  [ "$code" = 0 ] || grep -E -A 12 'Action failed|BUILD FAILED|^Error|Command failed' "$out.build.err" | head -n 60
  actions
fi
phase test
tcode=0
$b build "${flags[@]}" -j "${TEST_JOBS:-2}" --show-full-output "$@" > "$out.listing" 2> "$out.test.err" || tcode=$?
if [ "$tcode" != 0 ]; then
  echo "RETRY test after exit $tcode" | tee -a "$out.phases"; summary "$out.test.err" test-attempt1; cp "$out.test.err" "$out.test1.err"; actions
  tcode=0; $b build "${flags[@]}" -j "${TEST_JOBS:-2}" --show-full-output "$@" > "$out.listing" 2> "$out.test.err" || tcode=$?
fi
[ "$code" != 0 ] || code=$tcode
done_phase test $tcode
summary "$out.test.err" test
actions
$b kill > /dev/null 2>&1 || true
exit "$code"
