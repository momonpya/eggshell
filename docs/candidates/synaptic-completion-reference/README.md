# Test whether a completed recommendation walk restores original evidence

Freeze the three original questions, their available required evidence on LLVM publication 70 and the output allowance from the adjacent-citation comparison. The primary queries all returned incomplete in the 500 ms synaptic allowance. On the same topic, newly started clients sometimes returned 348 proposals and sometimes none. Both variants of that topic delivered the same 6/7 required originals.

For a reference measurement, keep the algorithm, snapshot, stored support facts, checks, relevance ranking and final packing unchanged. Give the same walk five seconds and 8,192 point requests while retaining its existing limits on returned facts and bytes. The actual hook retains its 30-second ceiling. Compare three new writable clients to the measured parent. Record the graph completion bit, fact and request counts, actually admitted proposals, exact model-facing originals and elapsed time for each topic. Two repetitions. Treat a partial response as partial. This experiment tests causation before porting a prepared routing index and is not proposed as a deployment setting.

## First-prompt results

Both repetitions finished the query's traversal. Each returned the same packet bytes as its independently started repeat. All clients pinned the same source publication and the same recommendation index root. The wider allowance changed all three packets compared to the primary controls. On topic 2 it reproduced the ordinary control packet from the run in which the existing walk finished. The required original ranges that reached the initial packet were identical across all of these runs. [Native receipts and audited coverage](first-hooks.json)

| Topic | Proposals after completion | Required items covered by those proposals' source ranges | Required items in actual packet | First hook, seconds |
| --- | ---: | ---: | ---: | --- |
| 1 | 478 | 2/5 | 3/5 | 13.298, 13.291 |
| 2 | 348 | 4/7 | 6/7 | 10.885, 10.962 |
| 3 | 487 | 3/6 | 6/6 | 13.861, 13.938 |

The stored support, consumption and coquotation facts produced offers in these first chats. No usage offer appeared. The graph proposals on topics 1 and 2 still lacked full coverage of input-language tracking, and those on topic 1 lacked the trailing warning. The ordinary pre-selection offer ranges already covered all 18 items in the earlier instrumented run. Topic 3's actual packet includes the full warning even though its completed graph proposals do not cover it. Other inputs to the selector can therefore expose relevant originals beyond the graph offers. Widening this walk alone restored zero additional required items on this publication. The two repeats are independent first chats on one snapshot. They neither measure prior-turn reuse nor answer quality or answering tokens.
