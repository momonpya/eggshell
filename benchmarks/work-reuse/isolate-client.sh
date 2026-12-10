#!/bin/sh
# Denials apply to model tool commands. Native hooks still need their own DB.
# Supply all controller and grading directories (including other checkouts).
set -eu
[ "$#" -ge 4 ] || { echo "usage: $0 TRIAL SOURCE VISIBLE_RELATIVE_FILE PRIVATE_PATH..." >&2; exit 2; }
trial=$(cd "$1" && pwd -P); src=$(cd "$2" && pwd -P); visible=$3; shift 3
case "$visible" in ""|/*|..|../*|*/../*|*/..) echo "require a relative corpus file" >&2; exit 2;; esac
test -f "$src/$visible"
export CODEX_HOME="$trial/account"
canary="$trial/questions/isolation-probe"
test ! -e "$canary"
printf 'private control\n' > "$canary"
{
  printf '\n[permissions.trial.filesystem]\n'
  for path in "$trial" "$@"; do
    case "$path" in /*) ;; *) echo 'require absolute private paths' >&2; exit 1;; esac
    [ -e "$path" ]
    case "$src/" in "$path/"*) echo 'source cannot be under a denied path' >&2; exit 1;; esac
    printf '%s = "deny"\n' "$(jq -Rn --arg p "$path" '$p')"
  done
} >> "$CODEX_HOME/config.toml"
# If either positive or negative probe disagrees, no answer turn is admitted.
(cd "$src" && "$EGGSHELL_STUDY_CLI" sandbox -C "$src" -P trial -- /bin/sh -c '
  set -eu
  /bin/cat "$1" >/dev/null
  shift
  for hidden do
    if test -d "$hidden"; then
      if /bin/ls -a "$hidden" >/dev/null 2>&1; then exit 1; fi
    elif /bin/cat "$hidden" >/dev/null 2>&1; then exit 1; fi
  done
' sh "$visible" "$canary" "$@")
# Refuse a generate/admit run if the effective configuration has changed since
# the positive and negative checks. This file lives outside the model workspace.
openssl dgst -sha256 -r "$CODEX_HOME/config.toml" | cut -d' ' -f1 > "$trial/isolation.sha256"
