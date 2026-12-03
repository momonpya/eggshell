# Native hook receipts

Unadopted diagnostics in the development candidate. Normal use assumes a warmed
DB. Cache ownership and warming do not supply an LLM-token reduction claim when
the same body is delivered. These records do not change the public handoff format.

Each native invocation gets a random identity before stdin is read. Its private
records live at `EGGSHELL_DATA_ROOT/receipts/<identity>/`, independently of the
chat directory and DB graph. Each process atomically replaces its own stage file;
there is no shared log lock. Files use mode 0600 and directories use 0700.

| Stage | Observation |
| --- | --- |
| `ingress.json` | The ingress task started, with the absolute deadline. |
| `request.json` | Parsed event/session/turn, input byte count and input-read time. |
| `failure.json` | A caught ingress/request error, when available. |
| `search.json` | Semantic state, selected route, stage durations, returned completion counts and the final selected-equality locator when available. |
| `selection-*.json` | Checked chosen-extraction comparisons and current Union generators for offline replay; whole-delivery causal ancestry remains untracked. |
| `numerical-*.json` | Actual cache-availability probes, scoring counts/times and the observation's completion state. |
| `dispatch.json` | Manager handler duration and success/error. |
| `transport.json` | Terminal-capture, manager-start and RPC durations. |
| `published.json` | Exact stdout bytes, byte count, SHA-256, reply validity and monotonic start/flush/deadline times. |
| `ack.json` | Whether the acknowledgement RPC completed and whether the live offer was accepted. |

Empty responses also receive publication records. When ingress stalls, the
hook can publish and record an incomplete response while its input task is
still waiting.
Missing stages show which boundary was not observed; they are not zero durations
or evidence of a completed search. `replyComplete` means that the transport reply
was a valid hook object. The semantic search status is a separate observation.

The hook writes the stdout receipt after flushing and before acknowledging a
live offer. It can record a failed or empty request without starting a chat
manager. A receipt write failure is reported on stderr. A process-local
watchdog can emit the incomplete response if the hook cannot claim stdout in
time. This last-resort response carries no delivery acknowledgment and may
lack a publication record. The watchdog also bounds a blocked flush. A stdout
flush only verifies the producer's side of delivery.

## Numerical observations

The built-in provider receives the same receipt identity inside its request;
provider commands and index-lane identities remain stable. `source` and `query`
counters distinguish valid hits, files observed absent after a failed probe,
and existing/unusable records. They count initial availability probes, including
repeated source-window references, rather than unique DB keys or repair rereads.
Query probes describe availability before query preparation; source repair is
still prohibited for ordinary cold durable windows.

`corpus` records requested documents/window references, cache-owned document
count, and whether the purpose is discovery or source focus. Focus views may
need derived windows even when all original DB windows are warm. A running checkpoint is published on the first source probe, every 32
source probes and query probes. The provider replaces it with `completed` or
`failed` when that request returns. If killed, its last checkpoint is an observed
prefix, with up to 31 subsequent source probes unrecorded. Never extrapolate its
hit rate to the requested corpus or treat a missing/custom-provider record as
zero misses. `cacheMs`, `queryMs` and `scoreMs` are nested measurements and must
not be added as disjoint durations. Query time includes preparation and cache IO.

`encoder` is null until an encoder reply is observed. Its microsecond counters
separate startup imports, model-lease wait, FastEmbed import/constructor,
query/source embedding and NumPy scoring; `modelLoaded` records whether that
process initialized the encoder. Lazy initialization during embedding stays in
embedding time. These observations are nested inside provider timings. A killed
request can leave a running prefix or no encoder reply; neither means zero cost.
`phase` identifies the most recently observed provider boundary. The first
encoder reply and each embedding request/reply publish checkpoints as well.

See the [fixed size protocol](semantic-latency-protocol.md) and
[48-hook results](semantic-latency-results.md). Another chat with the same
question can reuse both its private question vector and the derived focus
windows produced by the first chat. The fresh/cached contrast alone does not
isolate the question vector's causal effect.

## Remaining requirements

This is a per-invocation audit trail, not a complete Phase 0 result. Selected
extraction premises can now be pinned and replayed outside the hook, with the
final visible/control owner lists retained through source and transport checks.
See [selected equality receipts](selection-audit.md). Matcher admission,
source-role witnesses and local causal ancestry remain untracked; there is no
delivery-wide classifier or Phase 3 fraction yet.
The original `hook output missing` incident is deferred at the user's request
on 2026-10-19 and excluded from current investigation. It may concern the Claude
environment, but neither that environment nor the cause is confirmed. It is not
resolved and does not block the remaining measurement work. Ingress fault
fixtures establish only their own mechanisms. DB-size-independent latency,
host ingestion, the pilot, proofs/rules, full experiments and paper are still
required by `GOAL.md`.
