#!/bin/sh
set -eu
root="$1"
mkdir "$root" "$root/ledger"
printf 'project\tseed\thistory\twording\trepetition\tperiod\ttreatment\ngo\t1\tinitial\toriginal\t1\t1\tfull\n' > "$root/design.tsv"
cell="$root/ledger/go-1-initial-original-1-full"
mkdir -p "$cell/attempt-1" "$cell/attempt-2"
check() { lake env lean --run benchmarks/work-reuse/Costs.lean "$root/design.tsv" "$root/ledger"; }
printf '%s\n' '{"protocolPassed":true,"finalUsageKnown":true,"observedInclusiveTokens":27,"total":{"inputTokens":21,"outputTokens":6,"totalTokens":27}}' > "$cell/attempt-2/usage.json"
check | jq -e '.completedCells==1 and .attempts==2 and .observedTokenLowerBound==27 and .unknownFinalCosts==1 and .allAttemptTokens==null' >/dev/null
printf '%s\n' '{"protocolPassed":false,"finalUsageKnown":true,"observedInclusiveTokens":6,"total":{"inputTokens":4,"outputTokens":2,"totalTokens":6}}' > "$cell/attempt-1/usage.json"
check | jq -e '.allAttemptTokens==33 and .unknownFinalCosts==0' >/dev/null
