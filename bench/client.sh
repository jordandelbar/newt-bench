#!/usr/bin/env bash
# Local run, after `LOCAL=1 BENCH_DIR=/tmp/bench bash bench/server.sh`:
#   LOCAL=1 BENCH_DIR=/tmp/bench RUN_ID=test NEWT_IMAGE=... TRITON_IMAGE=... TRITON_OLD_IMAGE=... \
#   BENCH_CONCURRENCY="1 8" bash bench/client.sh
set -euo pipefail

LOCAL=${LOCAL:-0}
BASE=${BENCH_DIR:-/var/bench}
MODELS_DIR=${MODELS_DIR:-$BASE/models}
read -ra PASSES <<< "${BENCH_PASSES:-nobatch batch2ms}"
read -ra SERVERS <<< "${BENCH_SERVERS:-newt triton triton-ort132 triton-pinned16}"
read -ra CONCURRENCY <<< "${BENCH_CONCURRENCY:-1 2 4 8 16 32 64}"
ROUNDS=${BENCH_ROUNDS:-2}
MEASURE_MS=${BENCH_MEASURE_MS:-5000}
OUT=$BASE/$RUN_ID
UV_VERSION=0.13.10
UV_SHA256=bf65ac1a0af10f92c522d91ac096c7c0a39657647b155577e7836c2cbbb4526c
PERF_ANALYZER=perf-analyzer==2.61.0
SERVER=127.0.0.1

read -r SERVER_CPUS CLIENT_CPUS < <(lscpu -p=CPU,CORE | awk -F, '!/^#/ {
    if (!($2 in cpus)) order[n++] = $2
    cpus[$2] = cpus[$2] == "" ? $1 : cpus[$2] "," $1
  }
  END {
    for (i = 0; i < n; i++) { h = i < n / 2 ? 1 : 2; half[h] = half[h] == "" ? cpus[order[i]] : half[h] "," cpus[order[i]] }
    print half[1], half[2]
  }')
[[ -n $SERVER_CPUS && -n $CLIENT_CPUS ]] || { echo "cannot split $(nproc) cpus in two"; exit 1; }

mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1

push_log() { [[ -z ${LOG_URL:-} ]] || curl -sf --max-time 20 -X PUT -T "$OUT/run.log" "$LOG_URL" > /dev/null || true; }
log() {
  echo "bench: $(date -u +%T) $*"
  push_log
}

upload() {
  local attempt
  for attempt in 1 2 3; do
    curl -sf --max-time 600 -X PUT -T "$BASE/$RUN_ID.tar.gz" "$RESULTS_URL" > /dev/null \
      && { log "uploaded $RUN_ID.tar.gz"; return 0; }
    log "upload attempt $attempt failed"
    sleep 10
  done
  return 1
}

finish() {
  local status=$?
  set +e
  docker logs gpumon > "$OUT/gpu-timeseries.csv" 2> /dev/null
  docker rm -f "${SERVERS[@]}" gpumon > /dev/null 2>&1
  # shellcheck disable=SC2046
  kill $(jobs -p) 2> /dev/null
  echo "{\"status\": $status, \"finished\": \"$(date -u +%FT%TZ)\"}" > "$OUT/status.json"
  log "finished with status $status"
  tar -czf "$BASE/$RUN_ID.tar.gz" -C "$BASE" "$RUN_ID"
  [[ $LOCAL == 1 ]] && { log "archive at $BASE/$RUN_ID.tar.gz"; return; }
  upload
  log "shutting down"
  shutdown -h now
}
trap finish EXIT

log "run $RUN_ID: ${SERVERS[*]}, $ROUNDS rounds, concurrency ${CONCURRENCY[*]}, server cpus $SERVER_CPUS, perf_analyzer cpus $CLIENT_CPUS"

log "installing perf_analyzer"
curl -sfL --retry 5 -o "$BASE/uv.tgz" "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz"
echo "$UV_SHA256  $BASE/uv.tgz" | sha256sum -c --quiet
tar -xzf "$BASE/uv.tgz" -C "$BASE"
export UV_CACHE_DIR=$BASE/uv-cache UV_PYTHON_INSTALL_DIR=$BASE/uv-python
UV=$BASE/uv-x86_64-unknown-linux-gnu/uv
"$UV" venv -q --clear --python 3.12 "$BASE/pa"
"$UV" pip install -q --python "$BASE/pa/bin/python" "$PERF_ANALYZER"
pa() { taskset -c "$CLIENT_CPUS" "$BASE/pa/bin/perf_analyzer" "$@"; }
pa --version

IMAGES=("$NEWT_IMAGE" "$TRITON_IMAGE" "$TRITON_OLD_IMAGE")
docker image inspect "${IMAGES[@]}" > /dev/null
docker run --rm --gpus all --entrypoint nvidia-smi "$NEWT_IMAGE" \
  --query-gpu=name,driver_version,memory.total,power.limit,clocks.max.sm --format=csv > "$OUT/gpu.csv"
docker image inspect "${IMAGES[@]}" --format '{{index .RepoTags 0}},{{.Id}},{{.Size}}' > "$OUT/images.csv"
for image in "$TRITON_IMAGE" "$TRITON_OLD_IMAGE"; do
  echo "$image $(docker run --rm --entrypoint sh "$image" -c 'ls /opt/tritonserver/backends/onnxruntime | grep -o "libonnxruntime.so.1\.[0-9.]*"' 2> /dev/null)"
done > "$OUT/triton-onnxruntime.txt"
[[ ! -d $BASE/triton-ort ]] \
  || echo "triton-ort132 $(ls "$BASE/triton-ort" | grep -o "libonnxruntime.so.1\.[0-9.]*")" >> "$OUT/triton-onnxruntime.txt"
python3 - "$OUT/meta.json" << PY
import json, sys
json.dump({
    "run_id": "$RUN_ID",
    "local": $([[ $LOCAL == 1 ]] && echo True || echo False),
    "zone": "${ZONE:-local}",
    "gpu_type": "${GPU_TYPE:-local}",
    "cpu": "$(awk -F': ' '/model name/ {print $2; exit}' /proc/cpuinfo)",
    "cpus": $(nproc),
    "server_cpuset": "$SERVER_CPUS",
    "perf_analyzer_cpuset": "$CLIENT_CPUS",
    "newt_commit": "${NEWT_COMMIT:-unknown}",
    "bench_commit": "${BENCH_COMMIT:-unknown}",
    "newt_image": "$NEWT_IMAGE",
    "triton_image": "$TRITON_IMAGE",
    "triton_old_image": "$TRITON_OLD_IMAGE",
    "perf_analyzer": "$PERF_ANALYZER",
    "servers": "${SERVERS[*]}".split(),
    "passes": "${PASSES[*]}".split(),
    "rounds": $ROUNDS,
    "concurrency": [$(IFS=,; echo "${CONCURRENCY[*]}")],
    "measurement_ms": $MEASURE_MS,
    "kernel": "$(uname -r)",
}, open(sys.argv[1], "w"), indent=2)
PY

event() { echo "$(date -u +%FT%T.%3NZ),$*" >> "$OUT/events.csv"; }
echo "timestamp,round,pass,server,phase,protocol,concurrency" > "$OUT/events.csv"

docker run -d --name gpumon --gpus all --entrypoint nvidia-smi "$NEWT_IMAGE" \
  --query-gpu=timestamp,utilization.gpu,utilization.memory,memory.used,power.draw,clocks.sm,temperature.gpu \
  --format=csv,noheader,nounits -lms 1000 > /dev/null

# docker stats counts part of the page cache: sum the processes' VmRSS instead.
sample_container() {
  local cg t0 u0 t1 u1 rss
  cg=/sys/fs/cgroup$(cut -d: -f3 "/proc/$(docker inspect -f '{{.State.Pid}}' "$1")/cgroup")
  echo "timestamp,cpu_percent,rss_mib" > "$2"
  t0=$(date +%s%N) u0=$(awk '/^usage_usec/ {print $2}' "$cg/cpu.stat")
  while sleep 1; do
    u1=$(awk '/^usage_usec/ {print $2}' "$cg/cpu.stat" 2> /dev/null) || break
    t1=$(date +%s%N)
    rss=$(sed 's|.*|/proc/&/status|' "$cg/cgroup.procs" 2> /dev/null | xargs -r awk '/^VmRSS/ {kb += $2} END {print kb / 1024}' 2> /dev/null)
    [[ -n $rss ]] || break
    echo "$(date -u +%FT%T.%3NZ),$(( (u1 - u0) * 100000 / ((t1 - t0) / 1000) ))e-3,$rss" >> "$2"
    t0=$t1 u0=$u1
  done
}

client_ticks() {
  awk -v cpus=",$CLIENT_CPUS," '$1 ~ /^cpu[0-9]+$/ && index(cpus, "," substr($1, 4) ",") {
    for (i = 2; i <= NF; i++) total += $i
    busy += $2 + $3 + $4 + $7 + $8
  } END { print busy, total }' /proc/stat
}

bench_server() {
  local name=$1
  shift
  local tag=round$ROUND/$PASS/$name
  local dir=$OUT/$tag started sampler proto port c
  mkdir -p "$dir"
  log "$tag: starting"
  # nvidia-smi reports the whole GPU: the report subtracts what was in use before the server.
  docker run --rm --gpus all --entrypoint nvidia-smi "$NEWT_IMAGE" \
    --query-gpu=memory.used --format=csv,noheader,nounits > "$dir/gpu-memory-before.txt"
  event "$ROUND,$PASS,$name,start,,"
  started=$(date +%s.%N)
  docker run -d --name "$name" --gpus all --network host --cpuset-cpus "$SERVER_CPUS" -v "$MODELS_DIR/$PASS:/models:ro" "$@" > /dev/null
  sample_container "$name" "$dir/container-timeseries.csv" &
  sampler=$!
  # Wait for the model, not the server: a server with an empty repository is ready too.
  for _ in $(seq 3000); do
    curl -sf "$SERVER:8000/v2/models/resnet50/ready" && break
    if [[ $(docker inspect -f '{{.State.Running}}' "$name" 2> /dev/null) != true ]]; then
      docker logs "$name" > "$dir/server.log" 2>&1
      log "$tag: exited before it was ready, see $tag/server.log"
      exit 1
    fi
    sleep 0.2
  done
  curl -sf "$SERVER:8000/v2/models/resnet50/ready" || { docker logs "$name" > "$dir/server.log" 2>&1; log "$tag: not ready after 10 minutes"; exit 1; }
  awk -v a="$started" -v b="$(date +%s.%N)" 'BEGIN { printf "%.2f\n", b - a }' > "$dir/startup-seconds.txt"
  event "$ROUND,$PASS,$name,ready,,"
  log "$tag: ready after $(cat "$dir/startup-seconds.txt") s"

  sleep 10
  event "$ROUND,$PASS,$name,idle,,"
  docker run --rm --gpus all --entrypoint nvidia-smi "$NEWT_IMAGE" \
    --query-gpu=memory.used --format=csv,noheader,nounits > "$dir/gpu-memory-idle.txt"

  for proto in http grpc; do
    port=$([[ $proto == http ]] && echo 8000 || echo 8001)
    event "$ROUND,$PASS,$name,warmup,$proto,"
    pa -m resnet50 -i "$proto" -u "$SERVER:$port" \
      --concurrency-range 8 --measurement-interval "$MEASURE_MS" > "$dir/$proto-warmup.log" 2>&1 || true
    for c in "${CONCURRENCY[@]}"; do
      log "$tag: $proto concurrency $c"
      event "$ROUND,$PASS,$name,measure,$proto,$c"
      measure() {
        pa -m resnet50 -i "$proto" -u "$SERVER:$port" \
          --concurrency-range "$c" --measurement-mode time_windows --measurement-interval "$1" \
          --stability-percentage 10 --max-trials 10 -f "$dir/$proto-c$c.csv" --verbose-csv
      }
      read -r busy0 total0 < <(client_ticks)
      # perf_analyzer writes no CSV when it cannot stabilize; try once more with longer windows.
      measure "$MEASURE_MS" > "$dir/$proto-c$c.log" 2>&1 \
        || { log "$tag: $proto concurrency $c unstable, retrying with longer windows"
             measure $((MEASURE_MS * 2)) >> "$dir/$proto-c$c.log" 2>&1; } \
        || log "$tag: $proto concurrency $c still unstable, see $tag/$proto-c$c.log"
      read -r busy1 total1 < <(client_ticks)
      busy=$(( 100 * (busy1 - busy0) / (total1 > total0 ? total1 - total0 : 1) ))
      echo "$busy" > "$dir/$proto-c$c-client-cpu.txt"
      (( busy < 80 )) || log "WARNING $tag: $proto concurrency $c: perf_analyzer cores ${busy}% busy, the client may be the limit"
    done
  done
  event "$ROUND,$PASS,$name,done,,"
  local csvs=("$dir"/*-c*.csv)
  [[ -e ${csvs[0]} ]] || { log "$tag: no measurement succeeded, see $tag/*.log"; exit 1; }
  # The same input on every server, so the report can compare what they compute.
  python3 - "$SERVER" "$dir/output.json" << 'PY' || log "$tag: output check failed"
import json, sys, urllib.request
host, out = sys.argv[1:]
url = f"http://{host}:8000/v2/models/resnet50"
inp = json.load(urllib.request.urlopen(url))["inputs"][0]
data = [(i * 7919 % 256) / 255 for i in range(3 * 224 * 224)]
body = {"inputs": [{"name": inp["name"], "shape": [1, 3, 224, 224], "datatype": "FP32", "data": data}]}
req = urllib.request.Request(url + "/infer", json.dumps(body).encode(), {"Content-Type": "application/json"})
json.dump(json.load(urllib.request.urlopen(req))["outputs"], open(out, "w"))
PY

  curl -sf "$SERVER:8000/metrics" > "$dir/metrics-8000.txt" || true
  curl -sf "$SERVER:8002/metrics" > "$dir/metrics-8002.txt" || true
  docker logs "$name" > "$dir/server.log" 2>&1
  docker rm -f "$name" > /dev/null
  wait "$sampler" || true
  log "$tag: done"
}

# Odd rounds run in the given order, even rounds in reverse.
for ROUND in $(seq "$ROUNDS"); do
  passes=("${PASSES[@]}") servers=("${SERVERS[@]}")
  (( ROUND % 2 )) || mapfile -t passes < <(printf '%s\n' "${PASSES[@]}" | tac)
  (( ROUND % 2 )) || mapfile -t servers < <(printf '%s\n' "${SERVERS[@]}" | tac)
  for PASS in "${passes[@]}"; do
    for name in "${servers[@]}"; do
      case $name in
        newt) bench_server newt -e MODEL_REPOSITORY=/models -e HTTP_ADDR=0.0.0.0:8000 -e GRPC_ADDR=0.0.0.0:8001 "$NEWT_IMAGE" ;;
        triton) bench_server triton "$TRITON_IMAGE" tritonserver --model-repository=/models ;;
        triton-pinned16) bench_server triton-pinned16 "$TRITON_IMAGE" tritonserver --model-repository=/models --pinned-memory-pool-byte-size=16777216 ;;
        # Triton 26.11 with its onnxruntime backend rebuilt against onnxruntime 1.32.0, see triton-ort/.
        triton-ort132) bench_server triton-ort132 -v "$BASE/triton-ort:/opt/tritonserver/backends/onnxruntime:ro" "$TRITON_IMAGE" tritonserver --model-repository=/models ;;
        triton-old) bench_server triton-old "$TRITON_OLD_IMAGE" tritonserver --model-repository=/models ;;
        *) log "unknown server $name"; exit 1 ;;
      esac
    done
  done
done

log "benchmark complete"
