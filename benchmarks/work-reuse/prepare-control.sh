#!/bin/sh
# Export exactly one tracked source revision and one study treatment.
set -eu
[ "$#" -eq 3 ] || { echo "usage: $0 REV full|without-transport|without-pre-deny NEW_DIR" >&2; exit 2; }
rev=$(git rev-parse --verify "$1^{commit}")
case "$2" in
  full) file='' ;;
  without-transport) file=Eggshell/Retrieval/Handoff.lean ;;
  without-pre-deny) file=Eggshell/Codex/PluginHooks.lean ;;
  *) exit 2 ;;
esac
mkdir "$3"
out=$(cd "$3" && pwd -P)
git archive -o "$out/source.tar" "$rev"
(cd "$out" && tar xf source.tar && rm source.tar)
if [ -n "$file" ]; then
  cp "$out/$file" "$out/before"
  case "$2" in
    without-transport)
      from='    Synapses.Transport.build source.synaptic'
      to='    Synapses.Transport.build #[]' ;;
    without-pre-deny)
      from='        if handoff.any (·.blocksCurrent) then'
      to='        if false then' ;;
  esac
  awk -v a="$from" -v b="$to" '$0==a {print b; n++; next} {print} END {if(n!=1) exit 1}' \
    "$out/before" > "$out/$file" || { echo 'control site missing or ambiguous, discard export' >&2; exit 1; }
  rc=0
  diff -u -L "a/$file" -L "b/$file" "$out/before" "$out/$file" > "$out/treatment.diff" || rc=$?
  [ "$rc" -eq 1 ]
  rm "$out/before"
fi
printf '%s\n' "$rev" > "$out/source-commit"
printf '%s\n' "$2" > "$out/treatment"
