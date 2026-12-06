# 二人・複数プロジェクトの勤務日再生

二人の模擬クライアントは、別々の私有領域の通常フックから同じプロジェクトDBを読み書きする。Android、Xen、Linux、コアダンプとELF、プロセスの生メモリ、サポート記録の6プロジェクトを一つずつ巡回する。各プロジェクトにDBを一つ設け、どちらの利用者もそのDBの出版サービスに接続する。各周回で二人が先に読み、続けて次の引き継ぎ記録を同じDBに保存する。次の周回では、相手が前回保存した原文も照会する。

Android、Xen、Linuxはそれぞれ2版の上流ソースを使用する。コアダンプとELFは前回のLLDB・readelfの元観測を使用する。生メモリは同じ公開AArch64コアダンプの書き込み可能セグメントから取り出し、`od` の2行を原文として保存する。メール、プロジェクト、FR、CR、反復する引き継ぎはMCP形式の固定入力を再生する。実際の外部サービスと回答モデルは呼び出さない。[AndroidとXenのソース](../tagged-source-history/README.md) · [Linuxのソース](../linux-version-history/README.md) · [コアダンプとELF](../native-output-history/README.md)

照会前の共有DBから、必要な原文の指紋と発生IDを固定する。実フックのstdoutと受領記録のSHA-256を照合し、30秒以内に実本文で確認できた原文だけを数える。保存は二人分の原文がDBで確認できてから次に進む。継続中の各ターンの本文を測るため、前のターンに配送された原文は合算しない。

## 始動試験

6プロジェクトを2周し、24フックで57/59件を配送し、24件すべてを保存した。フックの最長は0.494秒。欠けた2件は、継続中のXen 4.14の既定スケジューラの照会だった。同じチャットの初回フックには該当する原文が入っていた。始動試験のプロンプト間隔は1秒に設定した。実際の周回は22秒、最大の開始遅れは9秒だった。[各ターンの本文照合と保存記録](smoke.json)

本試験は同じ実行体で120秒ごとに二人のターンを開始し、240周回、合計480照会を予定する。開始時に対象DBを複製し、その後は一日を通じて保存を積み重ねる。8時間の完走、回答品質、実サービスでの業務利用はそれぞれ別途確認する。

## 再現用の入力

作業ディレクトリ内の `inputs.json` に、`versionFixtures`、`coreFixture`、`prefix`、`harnessBinaries`、`runtimeSha256` を指定する。`prefix` は対象実行体とMiniLMを含むインストール先。検査の実行体は `native_output_holdout`、`llvm_first_hook`、`source_holdout`。タグ別の取得・凍結専用実行体を使う場合は `sourceFixture` で指定できる。

作業ディレクトリの `bases/` に、以前の検証で保存した `android.egg`、`xen.egg`、`linux.egg`、`core.egg` の複製を置く。`fixtures/linux/` とAndroid・Xenの入力には、各版のソースと固定質問を置く。コア入力には各アーキテクチャの元観測に対応する原文参照を置く。`fixtures/memory/` には、公開AArch64コアのオフセット16384から8192バイトを取り出した `stack-segment.bin` と、オフセット4384を読む `od` の原文参照を置く。外部のMCP接続設定は不要。

`bash tools/research/workday-replay.sh FIXTURE_ROOT RUN_NAME 240 120` を実行する。実行中は `RUN_NAME/progress.jsonl` に各周回を追記し、完走時は `report.json` を出す。[再生ドライバ](../../../tools/research/workday-replay.sh)
