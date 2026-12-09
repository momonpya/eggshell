#!/bin/sh
# The scripted writer reads policy.conf but never reads notes.txt.
set -eu
[ "$#" -eq 3 ] || exit 2
mkdir "$3"
cp -R "$2/project.egg" "$3/work.egg"
printf '%s\n' '{"questions":[{"prompt":"What was observed?","paraphrase":"Which facts were read?","required":[{"name":"observed","path":"policy.conf","first":1,"last":1},{"name":"absent","path":"notes.txt","first":1,"last":1}]}]}' > "$3/reference.json"
"$1" freeze-natural "$2/workspace" "$3" "$3/reference.json"
jq -e '.storedOriginals.topics[0].items | (.initiallyUnavailable == ["absent"] and [.units[].names[]] == ["observed"])' "$3/freeze.json" >/dev/null
# Reconcile actual hook stdout, its recorded digest, and independently frozen
# original ranges. Compare with an empty body and reject an altered digest.
real="$2/full/hooks/repeat/UserPromptSubmit.stdout"
jq -jr '.hookSpecificOutput.additionalContext' "$real" > "$3/packet.txt"
sha=$(jq -r '.observations[] | select(.case=="repeat") | .promptSha256' "$2/full/result.json")
"$1" score-body "$2/workspace" "$3/work.egg" "$3/freeze.json" 1 "$3/packet.txt" "$sha" |
  jq -e '.eligible==1 and .delivered==1 and .initiallyUnavailable==["absent"]' >/dev/null
: > "$3/empty"
empty=$(openssl dgst -sha256 -r "$3/empty" | cut -d' ' -f1)
"$1" score-body "$2/workspace" "$3/work.egg" "$3/freeze.json" 1 "$3/empty" "$empty" |
  jq -e '.eligible==1 and .delivered==0 and .initiallyUnavailable==["absent"]' >/dev/null
if "$1" score-body "$2/workspace" "$3/work.egg" "$3/freeze.json" 1 "$3/empty" "$sha" >/dev/null 2>&1; then exit 1; fi
