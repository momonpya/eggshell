# 小型ローカルLLMによる原文の組の採点

Qwen3.5-0.8Bの4ビット版で、質問に関係する文を個別に拾う代わりに、同じ作業の操作や条件と結果を裏付ける原文の組を選べるか調べた。Redisは固定出版37の原出力をハッシュと範囲で照合した。別の題材には保存済みの `pkg-config` の共有リンク・静的リンクの原出力を使った。対象の違う原文を組み合わせた候補と、結果の原文を取り除いた対照を作った。各題材3問、その言い換え、候補の並びを反転した反復で計24件。採点に渡す質問と候補は対照・候補でハッシュ一致を確認した。[以前の固定出版での候補作成](../published-observed-line-bindings/paired-local-judgment.json) [コマンド観測](../observed-input-contrasts/results.json)

| 採点方式 | 関連度で正しい組を選択 | 条件と結果のつながりで正しい組を選択 |
| --- | ---: | ---: |
| 全候補を一度に提示して一つを選択 | 3/24 | 0/24 |
| 原文の組を独立に採点し単独首位を選択 | 6/24 | 6/24 |

一括方式は候補IDか棄権を一文字で返す。条件と結果を問う方式は、正しい組がある24件のうち22件で棄権した。正しい結果の原文を全候補から外すと、関連度は0/24件、条件と結果は10/24件で棄権した。全96応答が検査を通り、単独照会の最大は434 ms。

独立方式では候補同士を参照せず、条件と結果の各原文を直接提示した。`A`（支持する）と`B`（支持しない）の両方の確率を受け取り、その二値に条件付けて順位を比較した。360要求すべてで両方の確率が得られ、候補順を反転しても同じ値だった。両方式の6件はすべてRedis。一方の原文を差し替えた場合との差を両方向で取り、小さい方で順位を決めても6/24だった。結果が欠けた対照では両方式とも誤った組を過半の確率で支持する例が全24件にあった。各質問の採点時間の合計は片腕で最大1,246 ms。モデルは起動済みで、フック全体の時間は測っていない。

試験時の集計RSS最大は一括約3.27 GB、独立約2.16 GB。これに一時RAM領域約0.92 GBを確保した。終了時の試験プロセスは0件。選択器・配送本文・完了認定への変更はなく、外部の回答モデル、総トークン、並行フックは今回の測定外。今回の候補は実配送に組み込んでいない。[比較記録](result.json) [Lean実験器](../../../tools/research/LocalCausalJudgment.lean)

## 再現

`lake build paired_judgment local_causal_judgment` で実験器を作る。保存DBを `eggshell inspect-graph <db>` で読み出す。`paired_judgment prepare GRAPH FREEZE FIXTURE COMMAND_STUDY PLAN` で前述の出版37の凍結範囲、`redis-value-links-fixture.json` と `observed-input-contrasts/results.json` から計画を作る。

Qwen3.5-0.8B Q4_K_Mとllama.cpp b12110を下記の固定ハッシュで取得する。サーバーは個別のUnixソケットを使い、`--ctx-size 4096 --parallel 1 --threads 4 --threads-batch 4 --reasoning off` で起動する。一括方式は `local_causal_judgment SOCKET PLAN OUTPUT`。独立方式は `local_causal_judgment isolated SOCKET PLAN SCORES`、続いて `local_causal_judgment grade PLAN SCORES` で照合する。採点器は既存の候補IDだけを解決し、計画にないIDや不完全な確率を採用しない。 [モデルの説明](https://huggingface.co/Qwen/Qwen3.5-0.8B) [量子化したモデルの固定版](https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF/tree/6ab461498e2023f6e3c1baea90a8f0fe38ab64d0) [実行機の固定版](https://github.com/ggml-org/llama.cpp/releases/tag/b12110)
