# newt-bench

Benchmarks newt against Triton on a Scaleway L4.

- `infra/base`: the bucket and the kill switch. Applied once.
- `infra/bench`: the GPU VM, up for one run.
- `bench/server.sh`: runs at boot, fetches the model and the images, then starts
  `bench/client.sh`, the benchmark itself. perf_analyzer runs on the same VM, on half the
  cores; the server gets the other half.
- `triton-ort/`: Triton's onnxruntime backend built against onnxruntime 1.32, the release
  newt links. Triton 26.11 ships 1.31.1, which slows down under dynamic batching.
- `tools/report.py`: turns a run into the data file of the docs' benchmark page.

Each run records the newt and newt-bench commits it ran with in its `meta.json`.

The VM holds no key and shuts down after the run, or after 150 minutes. Every 10 minutes the
kill switch deletes benchmark VMs that are stopped or older than 2 hours, and their disks.

## First time

1. In the Scaleway console, under IAM, create two applications. Give each a policy on the
   `newt-bench` project and an API key that expires:
   - `tofu`: InstancesFullAccess, BlockStorageFullAccess, ObjectStorageFullAccess,
     ServerlessJobsFullAccess. Preferred Object Storage project: `newt-bench`.
   - `kill-switch`: InstancesFullAccess, BlockStorageFullAccess.
2. In Bitwarden, add three login items:
   - `newt-bench scaleway`: the `tofu` access key as username, the secret key as password,
     and a text field `project_id` holding the project ID.
   - `newt-bench scaleway kill-switch`: the `kill-switch` key, the same way.
   - `newt-bench tofu state`: a long random password. It encrypts the tofu state.
3. Then:

   ```
   nix develop
   export BW_SESSION=$(bw unlock --raw)
   just init
   just base-apply
   just kill-switch-run
   ```

   The kill switch should log `checked 0 VM(s)` (console: Serverless Jobs, kill-switch).

## A run

```
just push-newt
just push-triton-ort
just bench-up
just bench-logs
just bench-results
just bench-down
python3 tools/report.py results/<run>.tar.gz ../newt/default/docs/src/benchmark-data.js
```

Renew the kill switch key before it expires, or the VMs run without it.
