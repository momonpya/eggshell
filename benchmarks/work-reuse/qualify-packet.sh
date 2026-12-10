#!/bin/sh
# Record the actual first packet in an independent chat on a closed copy.
# Never open the answer or history writer's chat here.
set -eu
umask 077
[ "$#" -eq 5 ] || { echo 'usage: qualify-packet.sh TRIAL SOURCE QUESTION INSTALLED_PLUGIN NEW_OUTPUT' >&2; exit 2; }
t=$(cd "$1" && pwd -P); src=$(cd "$2" && pwd -P); question=$3
plugin=$(cd "$4" && pwd -P)
mkdir "$5"; out=$(cd "$5" && pwd -P)
export EGGSHELL_PREFIX="$t/prefix" EGGSHELL_CONFIG="$t/config.toml" EGGSHELL_DATA_ROOT="$t/private" EGGSHELL_PROFILE=work TMPDIR="$t/tmp" PLUGIN_ROOT="$plugin" HF_HUB_OFFLINE=1
unset CODEX_THREAD_ID CODEX_TURN_ID
bin="$EGGSHELL_PREFIX/libexec/eggshell"; hook="$plugin/bin/eggshelld"
chat=probe-$(basename "$out")-$$
# Run only on a disposable client. Do not shut down other clients' services.
cleanup() { "$bin" codex-daemon shutdown >/dev/null 2>&1 || :; "$bin" publication-control shutdown >/dev/null 2>&1 || :; }
trap cleanup 0
"$bin" egg warm project > "$out/warm.json"
jq -e '(.databases|length)==1 and (.databases[0].after|[.focus,.discovery]|all(.valid==.windows and (.valid|type)=="number"))' "$out/warm.json" >/dev/null
for ev in SessionStart UserPromptSubmit; do
  jq -nc --arg e "$ev" --arg c "$chat" --arg d "$src" --rawfile q "$question" \
    '{hook_event_name:$e,session_id:$c,turn_id:"probe",cwd:$d} + (if $e=="SessionStart" then {source:"startup"} else {prompt:$q} end)' |
    (cd "$src" && "$hook" codex-hook) > "$out/$ev.stdout"
done
r=$(jq -sre --arg c "$chat" '[.[] | select(.data.session==$c and .data.event=="UserPromptSubmit") | .receipt] | select(length==1) | .[0]' "$t"/private/receipts/*/request.json)
r="$t/private/receipts/$r"; test ! -e "$r/failure.json"
hash() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }
jq -e --rawfile bytes "$out/UserPromptSubmit.stdout" --arg sha "$(hash "$out/UserPromptSubmit.stdout")" '.data.output==$bytes and .data.sha256==$sha' "$r/published.json" >/dev/null
disposition=$(jq -er '.data.disposition | select(.=="empty" or .=="offered")' "$r/search.json")
if [ "$disposition" = offered ]; then
  jq -e '.data.offerAccepted==true and .data.rpcCompleted==true' "$r/ack.json" >/dev/null
fi
jq -rj '.hookSpecificOutput.additionalContext // ""' "$out/UserPromptSubmit.stdout" >"$out/packet.txt"
if [ "$disposition" = empty ]; then test ! -s "$out/packet.txt"; else test -s "$out/packet.txt"; fi
jq -e --slurpfile pub "$r/published.json" --arg sha "$(hash "$out/packet.txt")" --arg receipt "$(basename "$r")" '
  $pub[0].data as $p
  | select($p.replyComplete and ([$p.startedMs,$p.flushedMs,$p.deadlineMs]|all(type=="number"))
      and $p.startedMs <= $p.flushedMs and $p.flushedMs <= $p.deadlineMs)
  | {disposition:.data.disposition,route:.data.trace.semantic,receipt:$receipt,bodySha256:$sha,
     flushElapsedMs:($p.flushedMs-$p.startedMs),deadlineMarginMs:($p.deadlineMs-$p.flushedMs)}
' "$r/search.json" > "$out/qualification.json"
