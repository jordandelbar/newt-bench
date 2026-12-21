#!/usr/bin/env bash
# Local run, model only: LOCAL=1 BENCH_DIR=/tmp/bench bash bench/server.sh
set -euo pipefail

LOCAL=${LOCAL:-0}
BASE=${BENCH_DIR:-/var/bench}
MODEL_URL=https://github.com/onnx/models/raw/main/validated/vision/classification/resnet/model/resnet50-v1-12.onnx
MODEL_SHA256=3f03fdef724b22947eed826f1eef1dc5c34151bb4c37d634f1db89dfa2dd1526

mkdir -p "$BASE/models"
exec > >(tee -a "$BASE/server.log") 2>&1
log() { echo "bench-server: $(date -u +%T) $*"; }
[[ $LOCAL == 1 ]] || shutdown -h +150
on_exit() {
  local status=$?
  [[ $status == 0 || $LOCAL == 1 ]] || { log "failed with status $status, shutting down"; shutdown -h now; }
}
trap on_exit EXIT

log "waiting for the GPU"
for _ in $(seq 120); do nvidia-smi -L > /dev/null 2>&1 && break; sleep 5; done
nvidia-smi -L

log "downloading the model"
model=$BASE/resnet50.onnx
[[ -s $model ]] || curl -sfL --retry 5 -o "$model" "$MODEL_URL"
echo "$MODEL_SHA256  $model" | sha256sum -c --quiet
# Above 1, Triton turns dynamic batching on by itself, even without a dynamic_batching block.
for pass in nobatch batch8; do
  dir=$BASE/models/$pass/resnet50
  mkdir -p "$dir/1"
  cp "$model" "$dir/1/model.onnx"
  {
    echo 'name: "resnet50"'
    echo 'platform: "onnxruntime_onnx"'
    if [[ $pass == nobatch ]]; then
      echo 'max_batch_size: 1'
    else
      # At most 8 batch sizes, which fit onnxruntime 1.32's cache of 8 cuDNN plans per convolution.
      echo 'max_batch_size: 8'
      echo 'dynamic_batching { max_queue_delay_microseconds: 2000 }'
    fi
    echo 'instance_group [ { count: 1 kind: KIND_GPU } ]'
  } > "$dir/config.pbtxt"
done
[[ $LOCAL == 0 ]] || { log "model ready in $BASE/models"; exit 0; }

log "loading the images"
docker image inspect "$NEWT_IMAGE" > /dev/null 2>&1 \
  || curl -sf --retry 5 "$NEWT_IMAGE_URL" | gunzip | docker load
docker image inspect "$NEWT_IMAGE" > /dev/null
docker pull -q "$TRITON_IMAGE"
if [[ -n ${TRITON_ORT_URL:-} ]]; then
  mkdir -p "$BASE/triton-ort"
  curl -sf --retry 5 "$TRITON_ORT_URL" | tar -xz -C "$BASE/triton-ort"
fi
docker run --rm --gpus all --entrypoint nvidia-smi "$NEWT_IMAGE" -L

log "starting the benchmark"
base64 -d <<< "$CLIENT_SH" > "$BASE/client.sh"
exec bash "$BASE/client.sh"
