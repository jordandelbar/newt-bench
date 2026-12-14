# Each value is assigned before the export, since `export X=$(cmd)` hides a failing cmd from set -e.

# `bw get` matches names by substring, so "newt-bench scaleway" would also find the kill-switch item.
bw_item() {
  bw list items --search "$1" | jq -e --arg n "$1" \
    '[.[] | select(.name == $n)] | if length == 1 then .[0] else error("need exactly one Bitwarden item named \($n)") end'
}

tofu_item=$(bw_item 'newt-bench scaleway')
access=$(jq -er '.login.username' <<< "$tofu_item")
secret=$(jq -er '.login.password' <<< "$tofu_item")
project=$(jq -er '.fields[] | select(.name == "project_id") | .value' <<< "$tofu_item")
passphrase=$(bw_item 'newt-bench tofu state' | jq -er '.login.password')
export SCW_ACCESS_KEY=$access SCW_SECRET_KEY=$secret SCW_DEFAULT_PROJECT_ID=$project
export SCW_DEFAULT_REGION=fr-par SCW_DEFAULT_ZONE=fr-par-2
export TF_VAR_state_passphrase=$passphrase TF_VAR_project_id=$project
export BUCKET=newt-bench-${project:0:8} # infra/base names it the same way
unset tofu_item access secret project passphrase
