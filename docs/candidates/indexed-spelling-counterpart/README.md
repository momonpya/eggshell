# 固定出版で比較の片側から元観測を引く試験

通常の検索で候補が空になり、記録した略称から元観測が一つだけ復帰する場合を対象にする。元観測の所有者から同じ出版の比較相手を引けるよう、既存の比較索引の準備時に索引行を追加した。索引行は所有者ごとに32件・32 KiBまで。照会では所有者の属するDBの固定出版を照合し、該当する元観測一件を読む。実際の二つの入力・出力、記録範囲、ツール、ターン、変更された入力項目、出典、予算を照合して、二つの元観測を助言として配送する。候補が複数なら通常経路に戻る。準備は固定出版に対する明示的な操作として計測し、通常出版での増分保守は未実装。

元観測14件の出版23と、別の6件を持つ出版7を読取専用で開き、両条件で同じ実行体と設定を使用した。4質問を4並列、各2反復。両条件とも必要原文16/16件で全16フックの意味検索が完了した。日本語のTIFFだけが変わり、20原文・22,420バイトから必要な2原文・5,734バイトになった。ほかの6組の本文はバイト一致した。実フックの受領までの最長は対照1.536秒、候補1.444秒。実際の `pkg-config` で共有、静的、静的で一部依存を除く条件を記録した別出版で、3観測すべてから相手の自動選択を拒否した。計11件の点照会の検査、Leanビルド、契約監査が通過した。[受領記録の照合結果](result.json)

## 実際の回答での総トークン

同じ固定2 DBで、TIFFの初回と同じチャットでの継続を、gpt-5.6-luna/xhighで各2反復した。第2反復は条件順を反転。質問、回答欄、実行体は共通。App Serverは試験専用に設定した8フックを確認した。初回は両条件で各2/2原文が届いた。全8呼び出しでネイティブ受領とApp Serverの本文を照合し、対照の継続2件は空の本文だったことも確認した。失敗と回答モデルのツール呼び出しは0件。指定回答欄は対照8/10、候補10/10だった。

| 反復 | 初回・対照 | 初回・候補 | 継続・対照 | 継続・候補 |
| --- | ---: | ---: | ---: | ---: |
| 1 | 20,439 | 13,151 | 24,322 | 22,934 |
| 2 | 20,330 | 15,115 | 24,185 | 24,908 |
| 合計 | 40,769 | 28,266 | 48,507 | 47,842 |

cached input込みの総トークンは89,276→76,108、14.7%減。継続の第2反復は増加した。候補の継続は通常配送に進み、どちらの反復でも元のTIFF二つは再送されず、別の18原文を各21,028バイト追加した。TIFFの二つは初回から共にチャット内にあった。TIFF一題材の結果であり、正式な三題材の二周、出版差分、80人負荷は未検証。候補は未採用。

## 再現

1. [構造化入力](../structured-input-contrasts/candidate.patch)、[比較実験](../observed-intervention-routing/routing-study.patch)、[綴りによる復帰](../witnessed-spelling-admission/candidate.patch) と [受領検査](../witnessed-spelling-admission/receipt-audit.patch)、[範囲を限定する選択](../scoped-spelling-recovery/candidate.patch)、[この差分](candidate.patch) の順に適用する。
2. `eggshell`、`observed_contrast_trial`、`packet_answer_trial` をビルドする。構造化比較の手順で固定ソースを用意し、`observed_contrast_trial structured TRIAL seed 120000` と `prepare 120000`。別の作業ディレクトリで `EGGSHELL_STUDY_SECONDARY_FIXTURE=1` の6件、また別の作業ディレクトリで `EGGSHELL_STUDY_AMBIGUOUS_FIXTURE=1` の3件を取得・準備する。`structured-counterpart TRIAL ANCHOR CUE EXPECTED` で個別に照合する。両DBの `head` を固定し、両方を参照する設定でフックを実行する。
3. `EGGSHELL_STUDY_SPELLING_ADMISSION=1` と `EGGSHELL_STUDY_COMPACT_SPELLING_PAIR=1` を両条件で指定したまま、`EGGSHELL_STUDY_INDEXED_COUNTERPART` だけを対照0、候補1とする。回答比較は `packet_answer_trial` の `nativeHooks.indexedCounterpart` と [固定の質問・回答欄](../scoped-spelling-recovery/answer-fields.json) を使う。初回は [日本語のTIFFの原質問](../observed-intervention-routing/questions.json) を使用する。照会後に `structured-audit` を両DBにかけ、受領本文が固定出版にある原文を含むことを確認する。
