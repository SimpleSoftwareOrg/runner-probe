#!/usr/bin/env bash
# .probe/run.sh setup|build   (env: MODE PHASE SHARD SHARDS CHANGE MAXGB NAME)
set -euo pipefail
probe="$GITHUB_WORKSPACE/.probe"
simple_sha=5d2f821e88844e14d8d89510143be85fa2005c08
root="$GITHUB_WORKSPACE/simple"
logs="$RUNNER_TEMP/probe-logs"
cache="$RUNNER_TEMP/brcache"
brbin="$RUNNER_TEMP/bazel-remote"
br_sha=6a6b64666c2238ec6b49b7b29f5e41e4149de09417a0028897c9bffe40376876
mkdir -p "$logs"
now() { date +%s; }

case "$1" in
setup)
  s=$(now)
  echo "runner: $(nproc) cpu, $(free -m | awk '/Mem:/{print $2}') MiB, $(df -h / | sed 1d | tr -s ' ')"
  mkdir -p "$root" && cd "$root"
  git init -q
  git fetch -q --depth 1 https://github.com/SimpleSoftwareOrg/Simple "$simple_sha"
  git checkout -q FETCH_HEAD
  t1=$(now)
  GITHUB_REPOSITORY=SimpleSoftwareOrg/Simple .github/ci/setup.sh
  t2=$(now)
  GITHUB_REPOSITORY=SimpleSoftwareOrg/Simple .github/ci/image.sh
  t3=$(now)
  sed -i 's/docker run --rm/docker run --rm --network host/' .github/ci/in-image.sh
  grep -q -- '--network host' .github/ci/in-image.sh
  if [ "${NOCACHE:-}" = 1 ]; then touch .probe-nocache; else cp "$probe/cache.buckconfig" .buckconfig.local; fi
  cp "$probe/inside.sh" .github/ci/probe-inside.sh
  # the cache-only execution platform: run locally, look up and upload to the remote cache
  f=gate/toolchains/platforms.bzl
  if [ "${NOCACHE:-}" != 1 ]; then
  sed -i 's/^    cache_links = True,/&\n    c_compiler_allow_cache_upload = True,\n    cxx_compiler_allow_cache_upload = True,/' gate/toolchains/BUCK
  grep -c compiler_allow_cache_upload gate/toolchains/BUCK
  sed -i 's/native\.cxx_library(/native.cxx_library(\n        archive_allow_cache_upload = True,/; s/native\.cxx_binary(/native.cxx_binary(\n        allow_cache_upload = True,/; s/native\.cxx_test(/native.cxx_test(\n        allow_cache_upload = True,/' gate/rules/c.bzl gate/rules/third_party.bzl
  grep -c 'allow_cache_upload = True' gate/rules/c.bzl gate/rules/third_party.bzl
  sed -i 's/local_enabled = False,/local_enabled = True,/; s/remote_enabled = True,/remote_enabled = False,\n            remote_cache_enabled = True,\n            allow_cache_uploads = True,/' "$f"
  [ "${NOCACHE:-}" = 1 ] || grep -n -B2 -A6 'local_enabled' "$f"
  fi
  curl -fsSL --retry 3 -o "$brbin" https://github.com/buchgr/bazel-remote/releases/download/v2.6.4/bazel-remote-2.6.4-linux-amd64
  [ "$(sha256sum < "$brbin" | cut -c1-64)" = "$br_sha" ]
  chmod 755 "$brbin"
  t4=$(now)
  echo "TIMING fetch-simple $((t1-s)) gate+buck2 $((t2-t1)) image $((t3-t2)) bazel-remote+patch $((t4-t3)) total $((t4-s))" | tee -a "$logs/stages.txt"
  ;;
build)
  cd "$root"
  mkdir -p "$cache"
  echo "cache dir at start: $(du -sk "$cache" | cut -f1) KiB, $(find "$cache" -type f | wc -l) files"
  "$brbin" --dir "$cache" --max_size "${MAXGB:-30}" --storage_mode "${STORAGE:-zstd}" --grpc_address 127.0.0.1:9092 --http_address 127.0.0.1:9093 > "$logs/bazel-remote.log" 2>&1 &
  brpid=$!
  t0=$(now)
  for _ in $(seq 1 600); do curl -fs http://127.0.0.1:9093/status > /dev/null 2>&1 && break; sleep 1; done
  echo "TIMING bazel-remote-ready $(( $(now) - t0 )) s" | tee -a "$logs/stages.txt"
  curl -s http://127.0.0.1:9093/status | tee -a "$logs/stages.txt"; echo
  (
    echo -e "ts\tmem_used_mib\tmem_avail_mib\tdisk_used_gib\tbr_status" > "$logs/samples.tsv"
    while :; do
      echo -e "$(now)\t$(free -m | awk '/Mem:/{print $3}')\t$(free -m | awk '/Mem:/{print $7}')\t$(df -BG / | awk 'NR==2{gsub("G","",$3);print $3}')\t$(curl -s http://127.0.0.1:9093/status | tr -d ' \n')" >> "$logs/samples.tsv"
      sleep 30
    done
  ) &
  sampler=$!
  case "${CHANGE:-none}" in
    leaf) printf '\n' >> apps/demo/exit/load/demo_load.c ;;
    header) printf '\n' >> lib/base/core/buf.h ;;
    code)
      sed -i 's/memcmp(hay.ptr + i, needle.ptr, needle.len) == 0/memcmp(needle.ptr, hay.ptr + i, needle.len) == 0/' lib/base/core/src/str.c
      git diff --stat ;;
  esac
  git ls-files '*BUCK' | grep -v '^gate/' | sed 's#/BUCK$##' | sort -u > "$logs/packages.txt"
  if [ "${SHARDS:-1}" -gt 1 ]; then
    awk -v n="$SHARDS" -v i="$SHARD" 'NR % n == i % n' "$logs/packages.txt" > "$logs/mypackages.txt"
  else
    cp "$logs/packages.txt" "$logs/mypackages.txt"
  fi
  patterns="$(awk '{ print "simple//" $0 ":" }' "$logs/mypackages.txt" | tr '\n' ' ')"
  echo "packages: $(wc -l < "$logs/mypackages.txt")"
  mkdir -p "$RUNNER_TEMP/home"; out="$RUNNER_TEMP/home/probe-out"
  s=$(now)
  code=0
  if [ "${PHASE:-}" = smoke ]; then
    touch .probe-smoke; .github/ci/in-image.sh .github/ci/probe-inside.sh "$MODE" "$out" simple//lib/drv/blobs: || code=$?
  else
    # shellcheck disable=SC2086
    .github/ci/in-image.sh .github/ci/probe-inside.sh "$MODE" "$out" $patterns || code=$?
  fi
  e=$(now)
  echo "TIMING buck-total $((e-s)) exit $code" | tee -a "$logs/stages.txt"
  cp "$out".phases "$out".*.err "$out".listing "$logs/" 2>/dev/null || true
  awk '/^PHASE/{ if ($3=="start") st[$2]=$4; else printf "PHASEWALL %s %d s exit %s\n", $2, $4-st[$2], $6 }' "$out.phases" | tee -a "$logs/stages.txt" || true
  [ -s "$out.listing" ] && { .github/ci/results.sh "$out.listing" .github/ci/quarantine.txt "$logs/results.report" 2>&1 | head -n 15 | sed 's/^/RESULTS /' | tee -a "$logs/stages.txt" || true; }
  [ -s "$out.actions" ] && zstd -q -T2 "$out.actions" -o "$logs/actions.jsonl.zst" || true
  [ -s "$out.actions" ] && jq -r '.Event.data.SpanEnd | select(.data.ActionExecution) | .data.ActionExecution | [.name.category, (.allows_cache_upload|tostring), (.execution_kind|tostring), (.cache_upload_result|tostring), ((.wall_time_us//0)/1000000)] | @tsv' "$out.actions" | awk -F'\t' '{k=$1" upl="$2" kind="$3" upres="$4; n[k]++; w[k]+=$5} END{for(k in n) printf "ACTSUM %s n=%d wall=%.0f\n", k, n[k], w[k]}' | sort | tee -a "$logs/stages.txt" || true
  group="/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)"
  awk -F'\t' 'NR>1{ if (min==""||$3<min) min=$3; if ($4>maxd) maxd=$4; if ($2>maxm) maxm=$2 } END{ print "PEAK mem_used_mib " maxm " min_avail_mib " min " disk_used_gib_max " maxd }' "$logs/samples.tsv" | tee -a "$logs/stages.txt"
  echo "bazel-remote VmHWM: $(grep VmHWM /proc/$brpid/status)" | tee -a "$logs/stages.txt"
  curl -s http://127.0.0.1:9093/status | tee -a "$logs/stages.txt"; echo
  kill "$sampler" 2>/dev/null || true
  kill -TERM "$brpid"; wait "$brpid" 2>/dev/null || true
  for d in "$cache"/*; do
    echo "CACHEDIR $(basename "$d") files $(find "$d" -type f | wc -l) KiB $(du -sk "$d" | cut -f1)" | tee -a "$logs/stages.txt"
  done
  echo "CACHEDIR total KiB $(du -sk "$cache" | cut -f1)" | tee -a "$logs/stages.txt"
  df -h / | tee -a "$logs/stages.txt"
  du -sk buck-out 2>/dev/null | sed 's/^/buck-out KiB /' | tee -a "$logs/stages.txt" || true
  exit "$code"
  ;;
esac
