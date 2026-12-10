#!/bin/sh
# Run from the repository root; the two clients must be private, read-only
# copies of the closed publication, built by prepare-client.sh (answer).
set -eu
[ "$#" -eq 8 ] || { echo 'usage: run-pairs.sh SCORER SOURCE GRADE FULL_CLIENT FULL_PLUGIN CONTROL_CLIENT CONTROL_PLUGIN NEW_OUTPUT' >&2; exit 2; }
score=$1; src=$2; g=$3; a=$4; ap=$5; b=$6; bp=$7
mkdir "$8"; out=$(cd "$8" && pwd -P)
d=$(cd "$(dirname "$0")" && pwd -P)
for t in "$a" "$b"; do test -d "$t/work.egg"; if grep -Eq '^[[:space:]]*write[[:space:]]*=' "$t/config.toml"; then exit 1; fi; done
hash() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }
full_hash=$(hash "$a/prefix/libexec/eggshell"); control_hash=$(hash "$b/prefix/libexec/eggshell")
test "$full_hash" != "$control_hash" || { echo 'full and control are the same binary' >&2; exit 1; }
jq -n --arg a "$full_hash" --arg b "$control_hash" --arg f "$(hash "$g/freeze.json")" \
  '{fullRuntime:$a,withoutTransportRuntime:$b,frozenManifest:$f}' >"$out/identity.json"
for n in $(jq -r '.storedOriginals.topics[].topic' "$g/freeze.json"); do
  base=$(hash "$g/questions/$n.txt")
  jq -e --argjson n "$n" --arg b "$base" '.followupPromptSha256[$n-1]==$b' "$g/freeze.json" >/dev/null
  jq -e --argjson n "$n" --arg b "$base" '.prompts[$n-1].baseSha256==$b' "$g/paraphrases.json" >/dev/null
  for w in original paraphrase; do
    dir="$out/$n-$w"; mkdir "$dir"
    if [ "$w" = original ]; then cp "$g/questions/$n.txt" "$dir/question"; arms='full control'
    else jq -erj --argjson n "$n" '.prompts[$n-1].prompt' "$g/paraphrases.json" >"$dir/question"; arms='control full'; fi
    for arm in $arms; do
      if [ "$arm" = full ]; then t=$a; p=$ap; else t=$b; p=$bp; fi
      if "$d/../qualify-packet.sh" "$t" "$src" "$dir/question" "$p" "$dir/$arm" >"$dir/$arm.log" 2>&1; then :
      else
        rc=$?
        jq -n --arg arm "$arm" --argjson rc "$rc" '{status:"unscored",arm:$arm,exitCode:$rc}' >"$dir/$arm.failure.json"
        continue
      fi
      sha=$(jq -er '.bodySha256' "$dir/$arm/qualification.json")
      "$score" score-body "$src" "$t/work.egg" "$g/freeze.json" "$n" "$dir/$arm/packet.txt" "$sha" >"$dir/$arm/score.json"
    done
    if [ -f "$dir/full.failure.json" ] || [ -f "$dir/control.failure.json" ]; then
      jq -s '{status:"unscored",failures:.}' "$dir"/*.failure.json >"$dir/pair.json"
    else
      lake env lean --run "$d/Pair.lean" "$g/freeze.json" "$n" "$dir/full/score.json" "$dir/control/score.json" > "$dir/pair.json"
    fi
  done
done
