# 同じプロジェクトDBに保存した二つのLinux版の原文

同じ相対パスのKconfigでも、版によって依存条件、既定値、既定の有効化が変わる。v5.10とv6.12のNVMe TCPとfabrics、SATAのリンク電力、USB xHCIとRenesas R-Carを選んだ。入力は上流のタグから取得した6ファイルをSHA-256で固定した。Gitの管理情報やビルド結果を持たない二つのツリーを使った。[v5.10のNVMe](https://github.com/torvalds/linux/blob/v5.10/drivers/nvme/host/Kconfig) [v6.12のNVMe](https://github.com/torvalds/linux/blob/v6.12/drivers/nvme/host/Kconfig) [入力ハッシュ](sources.sha256)

[保存計画](capture.json)は、二つのツリーの計6セッションから、実際のネイティブフックを通じて4検索と12読み取りを単一のプロジェクトDBに保存する。[v5.10の質問](v5.10.json)と[v6.12の質問](v6.12.json)の各3問と各言い換えについて、版ごとに必要原文を6件固定した。照合器は対象ツリーのファイルの指紋を計算し、同じ相対パスでも別の指紋を持つ保存範囲を対象と数えない。誤った版の参照ツリーを割り当てた確認は検索前に拒否された。別の単一版のRedis保存履歴では、既に凍結した3問の分母をそのまま再現した。

各版を質問したまま実行ディレクトリだけを切り替え、固定出版23の複製を読み取り専用に使った。2つの複製で両数値索引57/57窓と原文・グラフ索引、未反映0件を確認した。3つの新規チャットを並行に起動する試験を各条件で2反復し、計16波を実行した。反復間で版の順序を反転し、2反復目に限って原文選択の候補も記録した。全24組で反復間のstdout本文がバイト一致した。

| 実行ディレクトリ | 指定した版の原文 | 対になる別版の原文 |
| --- | ---: | ---: |
| 質問と同じ版 | 48/48 | 48/48 |
| 質問と違う版 | 48/48 | 48/48 |

選択を記録した24フックでは、指定した48原文の全行が出典付きの候補に上がり、初期の共有原文選択に含まれた。フックの最長は0.657秒、本文は28,154〜28,228バイト。48フックで意味検索を完了し、照会によるwarm要求は0件。各フックで、必要箇所のグラフに付いた出典を実行ディレクトリの版と照合した。160の状態表示が一致し、実行ディレクトリと異なる版の元観測には過去履歴としての表示があった。

原文と指紋は区別されたが、48本文すべてに両版の異なる原文が入り、取得時に付けた版名付きの依頼文は本文に含まれなかった。たとえばSATAの既定値を答えるには、二つの原文のうち、指示された版の指紋を識別する必要がある。この試験の変更は取得・監査の研究用ツールに限った。回答品質、総トークン、実際の版名が付かない顧客ソースでの照合、80人の継続利用は未計測。[計測記録](result.json)

## 再現

`lake build eggshell source_holdout llvm_first_hook Eggshell.ContractAudit` でビルドする。`source_holdout capture TREE_ROOT DB_DIR EGGSHELL capture.json` の `TREE_ROOT` には、入力ハッシュにある `v5.10` と `v6.12` の二つのディレクトリを作る。取得後のDBを複製し、`source_holdout freeze TARGET_TREE DB_COPY QUESTION_FILE` で対象版の固定質問と原文を検査する。各複製で通常のwarmとdoctorを通す。

`llvm_first_hook stored-burst TRIAL RUNTIME_WORKSPACE FREEZE PREFIX DIGEST 3 OUTPUT` で固定出版を照会する。`EGGSHELL_STUDY_ORACLE_WORKSPACE` に指定版の参照ツリーを与えると、呼び出し時のディレクトリと監査対象を分けられる。これは監査実行体だけが使う設定で、フックには渡さない。言い換えは `paraphrase TRIAL/paraphrases.json PLAN_SHA256` を付ける。`audit-stored-burst` で同じstdoutを反対の版の原文とも照合する。`EGGSHELL_WINDOW_EVIDENCE_AUDIT=1` と `EGGSHELL_SHARE_FIT_OFFERS=1` を付けた診断波は `audit-stored-offers` で候補を検査できる。
