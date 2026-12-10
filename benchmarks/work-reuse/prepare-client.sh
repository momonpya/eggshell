#!/bin/sh
# Local isolated trial; registration and trust do not start an answer turn.
set -eu
umask 077
[ "$#" -eq 7 ] || { echo "usage: $0 RUNNER BINARY CPU_PREFIX PIN SOURCE seed|fresh|answer|extend NEW_TRIAL" >&2; exit 2; }
: "${EGGSHELL_STUDY_MODEL:?set the registered model id}"
runner=$1; exe=$2; cpu=$3; pin=$4; src=$5; mode=$6
test -f "$exe" && test -x "$exe" || { echo "require an executable regular file" >&2; exit 2; }
case "$mode" in seed|fresh|answer|extend) ;; *) exit 2;; esac
"$runner" check-corpus "$src" "$pin"
mkdir "$7"
trial=$(cd "$7" && pwd -P)
mkdir -p "$trial/account" "$trial/private" "$trial/tmp" "$trial/questions" "$trial/prefix/libexec" "$trial/prefix/share/eggshell"
ln -s "$exe" "$trial/prefix/libexec/eggshell"
test -d "$cpu/share/eggshell/minilm"
ln -s "$cpu/share/eggshell/minilm" "$trial/prefix/share/eggshell/minilm"
# Endpoint credentials, locks and worker state belong to this trial.
mkdir -m 700 "$trial/prefix/share/eggshell/numerical"
export CODEX_HOME="$trial/account" EGGSHELL_CONFIG="$trial/config.toml" EGGSHELL_PREFIX="$trial/prefix" TMPDIR="$trial/tmp" EGGSHELL_DATA_ROOT="$trial/private"
unset CODEX_THREAD_ID CODEX_TURN_ID PLUGIN_ROOT
printf 'default = "work"\n[eggs]\nproject = %s\n[profiles.work]\nread = ["project"]\n' "$(jq -Rn --arg p "$trial/work.egg" '$p')" > "$EGGSHELL_CONFIG"
case "$mode" in seed|extend) printf 'write = "project"\n' >> "$EGGSHELL_CONFIG";; esac
cat > "$CODEX_HOME/config.toml" <<CONF
model = $(jq -Rn --arg m "$EGGSHELL_STUDY_MODEL" '$m')
model_reasoning_effort = "xhigh"
project_doc_max_bytes = 0
approval_policy = "never"
web_search = "disabled"
default_permissions = "trial"
[features]
plugins = true
hooks = true
remote_plugin = false
multi_agent = false
[permissions.trial]
extends = ":read-only"
[permissions.trial.network]
enabled = false
CONF
if [ "$mode" != fresh ]; then
  : "${EGGSHELL_STUDY_CLI:?set the pinned codex executable}"
  "$runner" plugin "$trial" "$src"
  (cd "$src" && "$EGGSHELL_STUDY_CLI" --disable remote_plugin plugin marketplace add "$EGGSHELL_PREFIX" &&
    "$EGGSHELL_STUDY_CLI" --disable remote_plugin plugin add eggshell@eggshell)
  "$runner" corpus "$pin" trust "$trial" "$src"
fi
