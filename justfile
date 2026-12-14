set shell := ["bash", "-euo", "pipefail", "-c"]

newt_repo := "../newt/default"
zone := "fr-par-2"
s3 := "uv run -q --script tools/s3.py"

[group("infra")]
init:
  source tools/creds.sh; tofu -chdir=infra/base init && tofu -chdir=infra/bench init

# Bucket and kill switch.
[group("infra")]
base-apply:
  #!/usr/bin/env bash
  set -euo pipefail
  source tools/creds.sh
  key=$(bw_item 'newt-bench scaleway kill-switch' | jq -er '.login.password')
  export TF_VAR_kill_switch_secret_key=$key
  tofu -chdir=infra/base apply

# Fails if the base drifted from the code or a benchmark VM is left.
[group("infra")]
check:
  #!/usr/bin/env bash
  set -euo pipefail
  source tools/creds.sh
  key=$(bw_item 'newt-bench scaleway kill-switch' | jq -er '.login.password')
  export TF_VAR_kill_switch_secret_key=$key
  tofu -chdir=infra/base plan -detailed-exitcode
  vms=$(just _servers)
  [[ -z $vms ]] || { echo "benchmark VMs left:"; echo "$vms"; exit 1; }

# Builds newt at its current commit and uploads the image to the bucket, unless it is already there.
[group("images")]
push-newt backend="ort-cuda":
  #!/usr/bin/env bash
  set -euo pipefail
  source tools/creds.sh
  rev=$(jj -R {{newt_repo}} log -r 'latest(::@ ~ empty())' --no-graph -T 'commit_id.short()')
  image="localhost/newt:{{backend}}-$rev"
  key="images/newt-{{backend}}-$rev.tar.gz"
  {{s3}} exists "$key" && { echo "already uploaded: $key"; exit 0; }
  podman build -f {{newt_repo}}/dockerfiles/Dockerfile.{{backend}} -t "$image" {{newt_repo}}
  tar=$(mktemp --tmpdir newt-image.XXXXXX.tar.gz)
  trap 'rm -f "$tar"' EXIT
  podman save "$image" | gzip -1 > "$tar"
  {{s3}} upload "$tar" "$key"
  echo "uploaded $key ($(du -h "$tar" | cut -f1))"

# Starts a run on the image from `just push-newt`.
[group("bench")]
bench-up backend="ort-cuda":
  #!/usr/bin/env bash
  set -euo pipefail
  [[ "{{backend}}" != *=* ]] || { echo "arguments are positional: just bench-up BACKEND"; exit 1; }
  source tools/creds.sh
  vms=$(just _servers)
  [[ -z $vms ]] || { echo "benchmark VMs still exist:"; echo "$vms"; echo "run: just bench-down"; exit 1; }
  stock=$(curl -sf "https://api.scaleway.com/instance/v1/zones/{{zone}}/products/servers/availability?per_page=100")
  echo "L4-1-24G in {{zone}}: $(jq -r '.servers["L4-1-24G"].availability' <<< "$stock")"
  rev=$(jj -R {{newt_repo}} log -r 'latest(::@ ~ empty())' --no-graph -T 'commit_id.short()')
  key="images/newt-{{backend}}-$rev.tar.gz"
  {{s3}} exists "$key" || { echo "no $key in the bucket: just push-newt {{backend}}"; exit 1; }
  # The docs link the newt-bench commit.
  newt_commit=$(jj -R {{newt_repo}} log -r 'latest(::@ ~ empty())' --no-graph -T 'commit_id')
  bench_commit=$(jj log -r 'latest(::@ ~ empty())' --no-graph -T 'commit_id')
  [[ -n $(jj log -r "$bench_commit & ::main@origin" --no-graph -T commit_id) ]] \
    || { echo "newt-bench $bench_commit is not on main@origin"; exit 1; }
  run=$(date -u +%Y%m%dT%H%M%SZ)
  newt_url=$({{s3}} url get "$key" 4)
  results_url=$({{s3}} url put "runs/$run.tar.gz" 4)
  log_url=$({{s3}} url put "runs/$run.log" 4)
  export TF_VAR_run_id=$run TF_VAR_newt_image="localhost/newt:{{backend}}-$rev" \
    TF_VAR_newt_commit=$newt_commit TF_VAR_bench_commit=$bench_commit \
    TF_VAR_newt_image_url=$newt_url TF_VAR_results_url=$results_url TF_VAR_log_url=$log_url
  tofu -chdir=infra/bench apply
  echo "$run" > .last-run
  echo "run $run started: just bench-logs"

# Progress of the last run.
[group("bench")]
bench-logs:
  #!/usr/bin/env bash
  set -euo pipefail
  source tools/creds.sh
  run=$(cat .last-run)
  {{s3}} cat "runs/$run.log" 2>/dev/null | grep 'bench:' || echo "run $run: no log yet (the VM takes a few minutes to boot)"

[group("bench")]
bench-status:
  #!/usr/bin/env bash
  set -euo pipefail
  source tools/creds.sh
  vms=$(just _servers)
  echo "${vms:-no benchmark VM}"

# Downloads every run into results/.
[group("bench")]
bench-results:
  source tools/creds.sh; {{s3}} sync runs/ results

# Deletes the VM and its security group.
[group("bench")]
bench-down:
  source tools/creds.sh; tofu -chdir=infra/bench destroy

# Runs the kill switch now rather than at its next 10 minute tick.
[group("kill switch")]
kill-switch-run:
  #!/usr/bin/env bash
  set -euo pipefail
  source tools/creds.sh
  id=$(tofu -chdir=infra/base output -raw kill_switch_id)
  curl -sf -X POST -H "X-Auth-Token: $SCW_SECRET_KEY" -H "Content-Type: application/json" -d '{}' \
    "https://api.scaleway.com/serverless-jobs/v1alpha2/regions/fr-par/job-definitions/${id#*/}/start" > /dev/null
  echo "started, see the console: Serverless Jobs, kill-switch, Job runs"

_servers:
  @curl -sf -H "X-Auth-Token: $SCW_SECRET_KEY" "https://api.scaleway.com/instance/v1/zones/{{zone}}/servers?project=$SCW_DEFAULT_PROJECT_ID&tags=newt-bench" \
    | jq -r '.servers[] | "\(.name)\t\(.state)\tcreated \(.creation_date)"'

# Waits until an L4 is in stock, checking every 10 minutes.
[group("bench")]
wait-l4:
  #!/usr/bin/env bash
  url="https://api.scaleway.com/instance/v1/zones/{{zone}}/products/servers/availability?per_page=100"
  until curl -sf "$url" | jq -e '.servers["L4-1-24G"].availability != "shortage"' > /dev/null; do
    echo "$(date +%T) no L4 yet"
    sleep 600
  done
  echo "L4 available: just bench-up"
