#!/bin/bash
set -euo pipefail
umask 077
root=$(cd -- "${1:?fixture root}" && pwd)
name=${2:?run name}
rounds=${3:?round count}
cadence=${4:?seconds between rounds}
[[ "$name" =~ ^[a-zA-Z0-9_-]+$ && "$rounds" =~ ^[1-9][0-9]*$ && "$cadence" =~ ^[1-9][0-9]*$ ]]
inputs="$root/inputs.json"
versions=$(jq -er .versionFixtures "$inputs")
core=$(jq -er .coreFixture "$inputs")
prefix=$(jq -er .prefix "$inputs")
tools=$(jq -er .harnessBinaries "$inputs")
exe="$prefix/libexec/eggshell"
actual_runtime=$(shasum -a 256 "$exe" | cut -d ' ' -f 1)
test "$actual_runtime" = "$(jq -er .runtimeSha256 "$inputs")"
output_audit="$tools/native_output_holdout"
source_fixture=$(jq -er '.sourceFixture // ""' "$inputs")
source_fixture=${source_fixture:-"$tools/source_holdout"}
source_audit="$tools/llvm_first_hook"
output="$root/$name"
projects=(android xen linux core memory operations)
actors=(user-a user-b)
test ! -e "$output"
mkdir "$output"
mkdir -p "$output"/{host,events,projects,working}
export HF_HUB_OFFLINE=1 PYTHONDONTWRITEBYTECODE=1 EGGSHELL_PROFILE=work
unset PLUGIN_ROOT CODEX_THREAD_ID CODEX_TURN_ID OPENAI_API_KEY CODEX_API_KEY
unset EGGSHELL_OBSERVED_LINE_BINDINGS EGGSHELL_PUBLISHED_OPTION_BLOCKS
export EGGSHELL_PREFIX="$prefix"
workspace_for() {
  case "$1" in
    android|xen) printf '%s/%s/%s\n' "$versions" "$1" "$2";;
    linux) printf '%s/fixtures/linux/%s\n' "$root" "$2";;
    core) printf '%s\n' "$core";;
    memory|operations) printf '%s/fixtures/%s\n' "$root" "$1";;
  esac
}
env_for() (
  local user=$1 project=$2 workspace=$3
  shift 3
  cd "$workspace"
  export EGGSHELL_DATA_ROOT="$output/$user/private" TMPDIR="$output/$user/tmp"
  export EGGSHELL_CONFIG="$output/projects/$project/config.toml"
  exec "$exe" "$@"
)
for actor in host "${actors[@]}"; do mkdir -p "$output/$actor"/{private,tmp}; done
for project in "${projects[@]}"; do
  project_root="$output/projects/$project"
  mkdir -p "$project_root"
  db="$project_root/work.egg"
  if [[ -d "$root/bases/$project.egg" ]]; then cp -cR "$root/bases/$project.egg" "$db"; else "$output_audit" init "$db"; fi
  {
    printf 'default = "work"\n[eggs]\nproject = '
    jq -n --arg db "$db" '$db'
    printf '[profiles.work]\nread = ["project"]\nwrite = "project"\nhandoff_chars = 120000\n'
  } > "$project_root/config.toml"
  jq -cn --arg db "$db" --arg workspace "$root/fixtures" --arg identity "$(jq -er .identity "$db/head")" --arg key "$(openssl rand -hex 32)" \
    '{directory:$db,workspace:$workspace,grant:{database:$identity,capability:$key}}' > "$project_root/secret-host-row.json"
done
jq -s '{port:0,projects:.}' "$output"/projects/*/secret-host-row.json > "$output/host/secret-settings.json"
env_for host operations "$root/fixtures/operations" publication-host "$output/host/secret-settings.json" > "$output/host/host.log" 2>&1 &
publisher=$!
cleanup() {
  local user
  for user in "${actors[@]}" host; do env_for "$user" operations "$root/fixtures/operations" codex-daemon shutdown >/dev/null 2>&1 || true; done
  if ! env_for host operations "$root/fixtures/operations" publication-control shutdown > "$output/host/shutdown.log" 2>&1 ||
      [[ "$(cat "$output/host/shutdown.log")" == null ]]; then kill -TERM "$publisher" 2>/dev/null || true; fi
  wait "$publisher" || true
  find "$output/projects" "$output/host" -name 'secret-*.json' -type f -delete
}
trap cleanup EXIT
for attempt in $(seq 1 50); do
  if [[ -s "$output/host/private/publisher/endpoint.json" ]]; then break; fi
  kill -0 "$publisher"
  sleep 0.2
done
port=$(jq -er .port "$output/host/private/publisher/endpoint.json")
for project in "${projects[@]}"; do
  project_root="$output/projects/$project"
  jq --argjson port "$port" '{port:$port,project:.grant}' "$project_root/secret-host-row.json" > "$project_root/secret-grant.json"
  for actor in "${actors[@]}"; do
    env_for "$actor" "$project" "$root/fixtures" publication-attach "$project_root/work.egg" "$project_root/secret-grant.json" >/dev/null
  done
  unlink "$project_root/secret-grant.json"
  unlink "$project_root/secret-host-row.json"
done
unlink "$output/host/secret-settings.json"
call() {
  local actor=$1 project=$2 workspace=$3 session=$4 turn=$5 event=$6 destination=$7 fields=$8
  jq -cn --arg cwd "$workspace" --arg session "$session" --arg turn "$turn" --arg event "$event" --argjson fields "$fields" '
    {cwd:$cwd,session_id:$session,turn_id:$turn,hook_event_name:$event}+$fields' |
  env_for "$actor" "$project" "$workspace" codex-hook > "$destination"
  jq -e 'type=="object"' "$destination" >/dev/null
}
wait_pair() {
  local a=$1 b=$2 failure=0
  wait "$a" || failure=1
  wait "$b" || failure=1
  return "$failure"
}
summarize_workday() {
  jq -s --argjson elapsed "$1" '
    def sum: add // 0;
    def timely: .stdoutComplete and .hookMs <= 30000;
    def coverage:
      {eligible:(map(.static.eligible+.peer.eligible)|sum),
       deliveredWithin30s:(map(select(timely)|.static.delivered+.peer.delivered)|sum),
       maxHookMs:(map(.hookMs)|max),overDeadline:(map(select(.hookMs>30000))|length)} |
      .+{deliveredPercent:(if .eligible>0 then 100*.deliveredWithin30s/.eligible else null end)};
    [.[].deliveries[]] as $deliveries |
    [.[].verifiedWrites[]] as $writes |
    ($deliveries|coverage) +
    {elapsedSeconds:$elapsed,rounds:length,verifiedOriginalWrites:($writes|length),
     maxLatenessSeconds:(map(.latenessSeconds)|max),hooks:($deliveries|length),
     users:($deliveries|group_by(.actor)|map(
       .[0].actor as $actor | coverage +
       {actor:$actor, hooks:length, verifiedOriginalWrites:($writes|map(select(.actor==$actor))|length),
        peerEvidence:{eligible:(map(.peer.eligible)|sum),
                      deliveredWithin30s:(map(select(timely)|.peer.delivered)|sum)}}
     ))}' "$2"
}
record_tool() {
  local actor=$1 project=$2 workspace=$3 session=$4 turn=$5 folder=$6 name=$7 id=$8 params=$9 raw=${10}
  local details
  details=$(jq -cn --arg name "$name" --arg id "$id" --argjson input "$params" '{tool_name:$name,tool_use_id:$id,tool_input:$input}')
  call "$actor" "$project" "$workspace" "$session" "$turn" PreToolUse "$folder/$id-pre.json" "$details"
  jq -e '(.hookSpecificOutput.permissionDecision // "") != "deny"' "$folder/$id-pre.json" >/dev/null
  call "$actor" "$project" "$workspace" "$session" "$turn" PostToolUse "$folder/$id-post.json" "$(jq -cn --argjson details "$details" \
    --arg raw "$raw" '$details+{tool_response:{output:$raw,exit_code:0}}')"
}
wait_originals() {
  local db=$1 references=$2 frozen=$3 stderr=$4 started=$SECONDS
  until "$output_audit" freeze "$db" "$references" "$frozen" > /dev/null 2> "$stderr"; do
    if (( SECONDS-started >= 45 )); then cat "$stderr" >&2; return 1; fi
    sleep .3
  done
}
seed_memory() {
  local w="$root/fixtures/memory" d="$output/projects/memory" session=seed-memory
  local command='/usr/bin/od -An -tx1 -v -j 4384 -N 32 stack-segment.bin'
  local raw
  raw=$(cd "$w" && /bin/sh -c "$command")
  call user-a memory "$w" "$session" seed SessionStart "$d/session.json" '{"source":"startup"}'
  call user-a memory "$w" "$session" seed UserPromptSubmit "$d/prompt.json" '{"prompt":"Inspect the saved AArch64 stack memory bytes at offset 0x1120."}'
  record_tool user-a memory "$w" "$session" seed "$d" functions.exec_command native "$(jq -cn --arg cmd "$command" '{cmd:$cmd}')" "$raw"
  call user-a memory "$w" "$session" seed Stop "$d/stop.json" '{"last_assistant_message":"I recorded the stack memory window."}'
  wait_originals "$d/work.egg" "$w/references.json" "$d/seed-frozen.json" "$d/seed-save.log"
  call user-a memory "$w" "$session" seed SessionEnd "$d/end.json" '{}'
}
seed_operations() {
  local w="$root/fixtures/operations" d="$output/projects/operations" session=seed-operations kind line
  call user-b operations "$w" "$session" seed SessionStart "$d/session.json" '{"source":"startup"}'
  call user-b operations "$w" "$session" seed UserPromptSubmit "$d/prompt.json" '{"prompt":"Collect the four support records for mail, project, FR and CR."}'
  for kind in mail project fr cr; do
    case "$kind" in
      mail) line='MAIL-17 intake thread agreed to wait for the overnight UART log.';;
      project) line='PROJECT-31 release sign-off is owned by the validation team.';;
      fr) line='FR-42 requests a bounded retry when the device is in deep idle.';;
      cr) line='CR-58 changes the default only for the designated lab profile.';;
    esac
    caseRef="$(printf '%s' "$line" | cut -d ' ' -f1)"
    record_tool user-b operations "$w" "$session" seed "$d" "mcp__workday_${kind}__read" "$kind" "$(jq -cn --arg id "$caseRef" '{id:$id}')" "$line"
    jq -cn --arg name "$caseRef" --arg id "$kind" --arg line "$line"       '[{name:$name,occurrence:{session:"seed-operations",turn:"seed",useId:$id},line:$line}]' > "$d/$kind-references.json"
  done
  call user-b operations "$w" "$session" seed Stop "$d/stop.json" '{"last_assistant_message":"I recorded the four support items."}'
  jq -s add "$d/"*-references.json > "$d/seed-references.json"
  wait_originals "$d/work.egg" "$d/seed-references.json" "$d/seed-frozen.json" "$d/seed-save.log"
  call user-b operations "$w" "$session" seed SessionEnd "$d/end.json" '{}'
}
seed_memory
seed_operations
for project in "${projects[@]}"; do
  d="$output/projects/$project"
  case "$project" in
    android) workspace=$(workspace_for "$project" android-12.0.0_r1);;
    xen) workspace=$(workspace_for "$project" RELEASE-4.14.0);;
    linux) workspace=$(workspace_for "$project" v5.10);;
    *) workspace=$(workspace_for "$project" "");;
  esac
  end=$((SECONDS+35))
  until env_for host "$project" "$workspace" egg warm project > "$d/warm.json" 2> "$d/warm.stderr"; do
    if ! rg -q 'DB indexer is busy' "$d/warm.stderr" || (( SECONDS >= end )); then cat "$d/warm.stderr" >&2; exit 2; fi
    sleep .4
  done
  env_for host "$project" "$workspace" egg doctor > "$d/doctor.json"
  jq -e '.databases[0] | .state=="warm" and .operationPendingOwners==0' "$d/doctor.json" >/dev/null
done

# Seal each pair's DB before it reads or contributes its new observations.
save_cut() {
  local source=$1 destination=$2 name
  mkdir -p "$destination"
  name=$(jq -er .identity "$source/head")
  cp -c "$source/head" "$destination/head"
  cp -c "$source/$name.pages" "$destination/$name.pages"
  cmp "$source/head" "$destination/head"
}
round_score() (
  local actor=$1 index=$2 work="$round_dir/$1" project="$round_project"
  local session="$project-$actor" turn="turn-$round"
  local sourceDb="$output/projects/$project/work.egg" workspace tag topic list primary question saved last actorReceipt
  local cut="$work/cut" coreTopic arch prior peer kind
  mkdir -p "$work"
  save_cut "$sourceDb" "$cut/work.egg"
  topic=$(((round_cycle+index)%3+1))
  case "$project" in
    android|xen|linux)
      case "$project" in
        android) list="$versions/android"; tags=(android-12.0.0_r1 android-14.0.0_r1);;
        xen) list="$versions/xen"; tags=(RELEASE-4.14.0 RELEASE-4.19.0);;
        linux) list="$root/fixtures/linux"; tags=(v5.10 v6.12);;
      esac
      tag=${tags[$(((round_cycle+index)%2))]}
      workspace=$(workspace_for "$project" "$tag")
      "$source_fixture" freeze "$workspace" "$cut" "$list/$tag.json" > "$work/source-input.json"
      question=$(cat "$cut/questions/$topic.txt")
      primary=source
      ;;
    core)
      workspace=$(workspace_for "$project" "")
      archs=(aarch64 x86_64)
      kinds=(registers stack elf)
      arch=${archs[$(((round_cycle+index)%2))]}
      coreTopic=${kinds[$((topic-1))]}
      case "$coreTopic" in
        registers) question="What program counter and stack pointer were actually captured in linux-$arch.core?";;
        stack) question="What are the three observed stack frames from linux-$arch.core?";;
        elf) question="What ELF type, machine and entry point were observed for linux-$arch.out?";;
      esac
      cp "$core/trial/$arch-$coreTopic-references.json" "$work/static-references.json"
      primary=output
      ;;
    memory)
      workspace=$(workspace_for "$project" "")
      question="Which original bytes were read from AArch64 stack-segment.bin at file offset 0x1120? Quote both recorded rows."
      cp "$root/fixtures/memory/references.json" "$work/static-references.json"
      primary=output
      ;;
    operations)
      workspace=$(workspace_for "$project" "")
      kinds=(mail project fr cr)
      kind=${kinds[$(((round_cycle+index)%4))]}
      cp "$output/projects/operations/$kind-references.json" "$work/static-references.json"
      caseRef=$(jq -er '.[0].name' "$work/static-references.json")
      question="What did the original $kind record for $caseRef say? Quote its recorded decision or request."
      primary=output
      ;;
  esac
  if [[ "$primary" = output ]]; then
    "$output_audit" freeze "$cut/work.egg" "$work/static-references.json" "$work/static-frozen.json"
  fi
  peer=${actors[$((1-index))]}
  prior="$output/projects/$project/latest-$peer.json"
  if (( round_cycle>0 )); then
    "$output_audit" freeze "$cut/work.egg" "$prior" "$work/peer-frozen.json"
    caseRef=$(jq -er '.[0].name' "$prior")
    question="$question Also quote the latest attached handover for $caseRef."
  fi
  jq -cn --arg workspace "$workspace" --arg session "$session" --arg turn "$turn" --arg id "$actor"     '{workspace:$workspace,session:$session,turn:$turn,user:$id}' > "$work/client.json"
  if (( round_cycle==0 )); then
    call "$actor" "$project" "$workspace" "$session" "$turn" SessionStart "$work/session.json" '{"source":"startup"}'
  elif (( round_cycle%3==0 )); then
    call "$actor" "$project" "$workspace" "$session" "$turn" SessionStart "$work/session.json" '{"source":"resume"}'
  fi
  touch "$work/began"
  call "$actor" "$project" "$workspace" "$session" "$turn" UserPromptSubmit "$work/prompt.json" "$(jq -cn --arg prompt "$question" '{prompt:$prompt}')"
  jq -j '.hookSpecificOutput.additionalContext // ""' "$work/prompt.json" > "$work/body.txt"
  if [[ "$primary" = source ]]; then
    "$source_audit" audit-original-body "$cut" "$workspace" "$cut/freeze.json" "$topic" "$work/body.txt" > "$work/static-audit.json"
  else
    "$output_audit" audit "$cut/work.egg" "$work/static-frozen.json" "$work/body.txt" > "$work/static-audit.json"
  fi
  if [[ -s "$work/peer-frozen.json" ]]; then
    "$output_audit" audit "$cut/work.egg" "$work/peer-frozen.json" "$work/body.txt" > "$work/peer-audit.json"
  else
    printf '%s\n' '{"coverage":{"eligible":0,"delivered":0,"missing":[]}}' > "$work/peer-audit.json"
  fi
  actorReceipt=$(find "$output/$actor/private/receipts" -name request.json -newer "$work/began"     -exec jq -r --arg session "$session" --arg turn "$turn" '
      select(.data.event=="UserPromptSubmit" and .data.session==$session and .data.turn==$turn)|input_filename' {} +)
  test -n "$actorReceipt"
  receipt_dir=$(dirname "$actorReceipt")
  digest=$(shasum -a 256 "$work/prompt.json" | cut -d ' ' -f 1)
  jq -e --arg digest "$digest" '.data.sha256==$digest' "$receipt_dir/published.json" >/dev/null
  if [[ -s "$receipt_dir/search.json" ]]; then
    jq -c '.data.trace.semantic // "unknown"' "$receipt_dir/search.json" > "$work/semantic.json"
  else
    printf '%s\n' '"incomplete"' > "$work/semantic.json"
  fi
  jq -n --arg actor "$actor" --arg project "$project" --arg tag "${tag:-}" --arg session "$session" --arg topic "${coreTopic:-${kind:-$topic}}"     --slurpfile primary "$work/static-audit.json" --slurpfile peer "$work/peer-audit.json"     --slurpfile publication "$receipt_dir/published.json" --slurpfile semantic "$work/semantic.json"     --argjson round "$round" --argjson head "$(jq -er .revision "$cut/work.egg/head")" '
    {actor:$actor,project:$project,tag:$tag,session:$session,topic:$topic,round:$round,headBefore:$head,
      hookMs:($publication[0].data.flushedMs-$publication[0].data.startedMs),
      stdoutComplete:$publication[0].data.replyComplete,semantic:$semantic[0],
      bodySha256:$primary[0].bodySha256,static:$primary[0].coverage,peer:$peer[0].coverage}' > "$work/delivery.json"
)
save_actor() (
  local actor=$1 work="$round_dir/$1" project="$round_project" code session turn workspace line id
  session=$(jq -er .session "$work/client.json")
  turn=$(jq -er .turn "$work/client.json")
  workspace=$(jq -er .workspace "$work/client.json")
  id="HANDOVER-$project-$round-$actor"
  states=(recheck review accepted archive)
  code=${states[$((round_cycle%4))]}
  line="$id decision is $code after reviewing batch $round for $project."
  record_tool "$actor" "$project" "$workspace" "$session" "$turn" "$work" mcp__workday_case__read handover "$(jq -cn --arg id "$id" '{id:$id}')" "$line"
  call "$actor" "$project" "$workspace" "$session" "$turn" Stop "$work/stop.json" '{"last_assistant_message":"I recorded the workday handover."}'
  jq -cn --arg id "$id" --arg line "$line" --arg session "$session" --arg turn "$turn"     '[{name:$id,line:$line,occurrence:{session:$session,turn:$turn,useId:"handover"}}]' > "$work/new-references.json"
)

host_workspace="$root/fixtures/operations"
env_for host operations "$host_workspace" publication-control stats > "$output/start-publisher.json"
printf '%s\n' "$actual_runtime" > "$output/runtime.sha256"
start=$(date +%s)
jq -cn --argjson start "$start" --argjson cadence "$cadence" --argjson rounds "$rounds"   '{startEpoch:$start,cadenceSeconds:$cadence,rounds:$rounds,plannedSeconds:($cadence*$rounds),simulatedModelClients:2}' > "$output/started.json"
for ((round=0; round<rounds; round++)); do
  target=$((start+round*cadence))
  now=$(date +%s)
  if (( now<target )); then sleep "$((target-now))"; fi
  round_began=$(date +%s)
  round_project=${projects[$((round%${#projects[@]}))]}
  round_cycle=$((round/${#projects[@]}))
  round_dir="$output/working/round-$round"
  mkdir "$round_dir"
  round_score user-a 0 &
  p=$!
  round_score user-b 1 &
  q=$!
  wait_pair "$p" "$q"
  save_actor user-a &
  p=$!
  save_actor user-b &
  q=$!
  wait_pair "$p" "$q"
  jq -s add "$round_dir"/user-{a,b}/new-references.json > "$round_dir/new-references.json"
  db="$output/projects/$round_project/work.egg"
  wait_originals "$db" "$round_dir/new-references.json" "$round_dir/new-frozen.json" "$round_dir/publication.log"
  jq -c --arg project "$round_project" --argjson actors "$(printf '%s\n' "${actors[@]}" | jq -R . | jq -s .)" '
    .reads as $reads | .head.identity as $database |
    [$actors[] as $actor |
      ($reads | map(select(.occurrence.session==($project+"-"+$actor)))) as $matches |
      if ($matches|length)==1 and $matches[0].binding.database==$database then
        {actor:$actor, occurrence:$matches[0].occurrence, owner:$matches[0].binding.owner}
      else error("missing or ambiguous saved occurrence for " + $actor) end]' \
    "$round_dir/new-frozen.json" > "$round_dir/verified-writes.json"
  for actor in "${actors[@]}"; do
    cp "$round_dir/$actor/new-references.json" "$output/projects/$round_project/latest-$actor.json"
  done
  round_ended=$(date +%s)
  jq -s -c --argjson late "$((round_began-target))" --argjson elapsed "$((round_ended-round_began))" \
    --argjson revision "$(jq -er .head.revision "$round_dir/new-frozen.json")" \
    --slurpfile writes "$round_dir/verified-writes.json" '
      {latenessSeconds:$late,elapsedSeconds:$elapsed,verifiedWrites:$writes[0],
       verifiedWriteCount:($writes[0]|length),afterRevision:$revision,deliveries:.}' \
    "$round_dir"/user-{a,b}/delivery.json | tee "$output/events/$round.json" >> "$output/progress.jsonl"
  find "$round_dir" -depth -delete
done
now=$(date +%s)
finish=$((start+rounds*cadence))
if (( now<finish )); then sleep "$((finish-now))"; fi
env_for host operations "$host_workspace" publication-control stats > "$output/final-publisher.json"
summarize_workday "$(($(date +%s)-start))" "$output/progress.jsonl" > "$output/report.json"
cat "$output/report.json"
