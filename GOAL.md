# Eggshell：10〜80人・複数プロジェクトの共有記憶

## 現在地

### Leanで省略した検査と、中断した調査の初回配送（2026-12-01）

シナプス索引で一度検査した原文ハッシュと妥当性の証明を、推薦の生成まで渡す。受け取れる事実の条件と、候補を生成・拒否する結果が再計算版と一致することをLeanで証明した。生成コードでも推薦時の再ハッシュと再検査が消えた。索引のアドレスが同じ別の有効な事実への差し替えを拒否し、旧出版の読者は元の事実を取得した。固定した2出版の新規チャット6件では、同じ質問の親候補2反復と本文がすべてバイト一致。中断した調査は1/5・4/7・2/4件（10.27〜10.80秒）、完了した調査は4/4・7/7・7/7件（14.22〜15.10秒）。この候補は各条件1回で、両周の回答モデルの総トークン、品質、10並行・80人の常用は未検証。[索引と推薦の証明、実フック](https://github.com/momonpya/eggshell/tree/f39b6194/docs/candidates/checked-posting-reuse)

先行する原文のソートキーと受領済み行の処理も4件の同値定理で省略した。実フック24回では12組中10組の本文が一致。中断時の題材3では同一実行体でも探索の実時間上限によって0/4件と2/4件に分かれた。途中までに検査した推薦の採用は10月の試作に記録がある。未確認の反証に依存する利用ラベルを除外した今回の候補でも、中断時は7/16件、完了時は18/18件。後者は17.23〜21.96秒であり、この方式は採用しない。[24回の比較](https://github.com/momonpya/eggshell/tree/3ddaff77/docs/candidates/prepared-source-identities)・[部分探索の比較](https://github.com/momonpya/eggshell/tree/1c0a7252/docs/candidates/checked-synapse-prefix)

中断時の同じ3本文を、詰め合わせる直前の原文候補の和集合と照合した。必要な全行が候補にあったのは題材順に4/5・5/7・4/4件、実本文は1/5・4/7・2/4件。原文候補を作るまでに3件、候補から本文までにさらに6件が落ちた。未解釈の原子的な候補は0件で、監査を有効にした3本文は参照実行とバイト一致。次の比較では、前者3件は保存済みの行から候補を作る経路、後者6件は同一の枠で原文を選ぶ経路のどこで失われたかを個別に検査する。候補全体が含む範囲を実際の配送として数えない。[実際の選択候補と実本文](https://github.com/momonpya/eggshell/blob/1360bf3c/docs/candidates/renderer-offer-coverage/interrupted.json)

### 80人常用の判定と、初回配送で原文が消える位置（2026-12-01）

同じ実行体で、別々の調査を保存した二つのDBから、題材1〜3をそれぞれ新規チャットへ初回配送した。完了した調査は4/4・7/7・7/7件（14.30〜15.42秒）、中断した調査は1/5・4/7・2/4件（11.01〜11.87秒）。全6回で意味検索が完了し、未配送9件の原文も中断時のDBに存在した。抜粋を組み立てる直前の検索窓には、未配送9件のうち3件は全文、3件は一部だけがあり、3件は全く含まれなかった。完了した調査では同じ窓が全範囲を覆うのは11/18件だが、他の経路を含む実本文には18件すべてが載った。完了側の3件ではシナプス探索の完走記録はない。並列の実測は現候補で同一出版を3チャットが同時に読み最後の応答まで17.776秒を記録した1波。10並列で数秒、80人の同時読み書きを含む継続運用、両周の総トークン改善は未実証。[中断時の窓と実配送](https://github.com/momonpya/eggshell/blob/c337e526/docs/candidates/window-evidence-trace/interrupted.json)・[完了時の窓と実配送](https://github.com/momonpya/eggshell/blob/c337e526/docs/candidates/window-evidence-trace/completed.json)

異なる仕事で繰り返し確認した原文行を、ファイル指紋・原文・出典でまとめる案もLeanで再生した。中断時に、両方の仕事の検索窓が触れた連続範囲から未配送行をすべて足すと、現本文を一切削らない条件でも3/5・5/7・3/4件。各問で2.9万〜3.4万文字の追加が要る。既に届いた行に挟まれた部分だけを足す案では3/5・4/7・3/4件。いずれも実フックへの採用は見送った。次の検証対象は、窓が全文を持ちながら落ちた3件の、原文座標から最終本文までの対応である。既存本文の必要項目を失わず、同一予算の実配送で回復したかを計る。窓にない6件に対して同じ修正で足りるとは仮定しない。[反復読み取りの診断](https://github.com/momonpya/eggshell/tree/59c16bf6/docs/candidates/repeated-source-runs)

### 初回配送の検証費用と中断した調査の未配送9件（2026-12-01）

実フックの原文照合を、同じ読み取り元の全行との比較から、所有者・元出力の開始位置・終了位置による点照会に変更した。束と個別の推薦の受領記録は一度照合した結果を共有する。出版39の実本文を各3回照合したところ、2.71〜2.84秒が0.10〜0.12秒になり、証拠区間・出典・構造化データのパス・不確かな所有者の集合がすべて一致した。初回フック全体では出版39が17.31〜17.96秒から11.00〜11.95秒、出版66は14.21〜15.42秒で従来とほぼ同じ。全6本文とシナプスの配送判定が一致し、配送数は中断7/16件、完了18/18件。出版66の2同時は今回の対照17.407秒、候補15.300秒、候補3同時は17.776秒で全クライアントの意味検索・必要原文の配送が完了した。いずれも1波で、10同時・p99・80人常用を示す値ではない。両周の回答試験と採用は保留。[原文照合の反復](https://github.com/momonpya/eggshell/blob/f9f0351d/docs/candidates/indexed-delivery-witnesses/packet-verification.json)・[6本文の照合](https://github.com/momonpya/eggshell/blob/f9f0351d/docs/candidates/indexed-delivery-witnesses/real-hooks.json)・[並行試験](https://github.com/momonpya/eggshell/blob/f9f0351d/docs/candidates/indexed-delivery-witnesses/readers.json)

中断時の未配送9件では、すべての必要行について、その行を実際に読んだ所有者の少なくとも一つから別の原文が届いていた。しかし位置の確定したシナプスの束が触れたのは2件で、1件は部分一致、1件は元出力の完全な範囲に到達して本文で落ちた。残る7件は、ファイル行・元出力のどの凍結範囲にも束が触れていなかった。表示済みの所有者の全ファイル行をまとめると、枠12万文字に対して出典付き原文だけで18.8万〜19.1万文字になる。今回の質問が明示したファイルと語を優先する別候補も実フックで試した。中断時の題材3で340行が一致し、243行を新たに入れた結果、必要なキャッシュキーの原文が落ちて2/4件から1/4件になったため未採用。次は、7件に対する現在の質問のベクトル窓と元出力座標の重なりを検査し、候補の生成と予算配分のどこに変更が必要かを区別する。[範囲ごとの追跡](https://github.com/momonpya/eggshell/blob/c10a7b87/docs/candidates/cited-resource-terms/interrupted-line-trace.json)・[未採用案の実測](https://github.com/momonpya/eggshell/blob/c1c518b8/docs/candidates/inquiry-only-source-terms/real-hooks.json)

### 完了した調査と、中断時点の調査を別チャットで再利用した結果（2026-12-01）

同じ候補実行体の初回フックで、完了したLLVM調査の出版66では18/18件届いた。別の空DBから始めた調査は取得費用の上限で最終回答の前に停止した。出版39では、37回のツール操作の引数・出力がすべて日誌と一致し、配送前に確定した必要原文は16件だった。Leanでこの出版の原文行索引を開き、4,447行のうちに全16件の範囲が揃っていることも確認した。別々の新規チャットの初回本文には、題材順に1/5・4/7・2/4件（合計7/16件）が届いた。17.314・17.408・17.962秒で、意味検索とシナプス探索は毎回完了した。調査内容の異なる2出版の差から、最終回答の有無だけが原因とは判断できない。[出版39の原文行索引と実配送](https://github.com/momonpya/eggshell/blob/353a8cdd/docs/candidates/cited-resource-terms/interrupted-first-hooks.json)

出版66を同時に読んだ2チャットは4/4件・7/7件で、最後の応答まで23.682秒だった。1回の同時試験であり、10並列で数秒、80人の継続運用、回答モデルによる両周の総トークン改善・品質は未確認。次は出版39の未配送9件について、索引からWork・消費辺を経て選択候補に入ったか、本文の予算配分で落ちたかを区別する。現候補では過去の主張の直接引用から得た原文が空なら、ファイル内の語を引く経路に入れない。採用前に両出版で初回配送を再確認する。[2チャットの受領記録](https://github.com/momonpya/eggshell/blob/40ded32d/docs/candidates/cited-resource-terms/two-readers.json)

### 出版66の実フックで題材1〜3の必要原文が18/18件届いた（2026-12-01）

指定したファイルの版に対し、質問のオプションまたは引用した識別子が、入場した Work の原文に実際にある場合に、そのファイルを引用した過去の主張の識別子もたどる。ファイル内の語から行を引く索引と、主張の原文位置から識別子を引く索引は出版時に更新する。読み取り元とバイトが同じ原文をグラフ本文がすでに運んでいるときは、その行を再度課金しない。

同じ固定出版に独立した3つの新規チャットから問い合わせた。初回の実本文で、題材1は4/4件・14.293秒、題材2は7/7件・14.842秒、題材3は7/7件・15.471秒だった。題材1の1項目は配送前の原文監査でDBにないため分母外。題材3の追加フレームは1,635行の内容・出典をDBと再照合した。直前の候補は16/18件。質問からの一致を要求しない試行では題材3が回復する一方で題材2の消費辺由来の4行を失い、17/18件だった。[索引の実装](https://github.com/momonpya/eggshell/commit/248184b3)・[途中の試行](https://github.com/momonpya/eggshell/blob/8a6bb06f/docs/candidates/cited-resource-terms/joined-hooks.json)・[3題材の実配送](https://github.com/momonpya/eggshell/blob/8a6bb06f/docs/candidates/cited-resource-terms/activated-hooks.json)

次の独立seedと回答試験用に候補 `749328e6`、実行体SHA-256 `1f5338bb5e2b2e3d2f3f47965ad204d001848ecbb2702583865ad93690e4a487` を固定した。空DB、新規チャット、同じLLVM、gpt-5.6-luna/xhigh、プロジェクト指示なし。初回3問の合格だけで本体採用にはしない。両周と反復の総トークン・品質、並行性能、異なるseedでの配送を別途測る。

### 質問で指定したファイルの根拠を、元の Work をまたいで配送（2026-12-01）

同じ出版66・同じ質問・12万文字枠で、質問がファイルを明示し、入場した観測の指紋が一つに定まる場合に、そのファイルへの直接引用を出典付きで集めた。新規チャットの初回フックで確認した必要な原文は、題材順に4/4・7/7・5/7件。消費の辺を使う対照の4/4・6/7・3/7件から、合計13/18件が16/18件になった。応答は14.255・14.887・15.367秒。題材2と3で追加した本文には同じ1,474行が入り、各行の内容と読み取り元をDB原文と照合した。

題材3の未配送は、出力を作らない処理とフロントエンドのジョブを構築する処理の2件。DBにある必要項目の98%という条件は未達。今回の3件は独立した初回フックで、回答モデルは呼んでいない。2周の総トークン削減率・品質は未測定。実装と計測を候補ブランチに保存した。[実装](https://github.com/momonpya/eggshell/commit/4fafb9e5)・[実フックの受領記録](https://github.com/momonpya/eggshell/blob/7e9a59c2/docs/candidates/inquiry-resource-evidence/first-hooks.json)

### 消費の辺と直接引用を、同じ出版66の実フックで比較（2026-12-01）

生成元から消費の辺を引く索引を初回フックにつないだ。元の出力・ファイル指紋・行に一致する範囲だけを、実際に表示したWorkから取得する。既存の表示範囲の重複を除き、追加するファイル・読み取り・原文行の費用を一度ずつ数えた。追加できた原文は題材順に77・59・29行、必要項目は対照と同じ4/4・6/7・3/7件で、最長14.436秒だった。索引だけを追加した対照の本文は、前回の対照用本文（引用修正あり）と3題材ともSHA-256が一致した。[実フックと辺の照会件数](https://github.com/momonpya/eggshell/blob/64d7904e/docs/candidates/observed-producer-delivery/first-hooks.json)

周辺の履歴より先に根拠の費用を確保する案も調べた。グラフに入ったWorkから直接引用された原文は3問とも同じ2,215行・119,184文字で、Workグラフと出典を含む12万文字枠に収まらなかった。今回の質問でベクトルが推薦した読み取りとの共通部分を先に確保すると、題材2では従来欠けていた問い合わせ結果の4行が届く代わりに、入力言語の状態を示す8行が落ちた。同一Workで照合した場合は順に4/4・6/7・1/7、同じファイル指紋と行を別Workが観測した場合も許すと4/4・6/7・2/7だった。[全引用の費用](https://github.com/momonpya/eggshell/blob/2aef4b51/docs/candidates/direct-work-evidence-budget/all-admitted.json)・[同一Workでの比較](https://github.com/momonpya/eggshell/blob/f3bf1fe3/docs/candidates/direct-work-evidence-budget/nominated-reads.json)

実際のstdoutから直接引用の部分だけを取り出し、DBの行・バイト・宣言された観測元を再照合した。両方式の原文座標は3題材とも一致し、その部分だけでそれぞれ2/4・5/7・1/7件。題材3は749行あっても残る6項目の原文は各0行だった。このseedでは、推薦された8所有者に根拠を限定する方式で目的を達成できない。次に検査するのは、関連するWorkから引用や消費で到達した別の所有者の根拠と、すでに選んだ履歴の双方を同じ原文単位で価格付けできるかという点。今回の候補は未採用。新規seedからの2周のモデル回答、総トークン改善率と並行性能は未測定。[実際の座標と各項目の照合](https://github.com/momonpya/eggshell/blob/ed7f8c0a/docs/candidates/direct-work-evidence-budget/coordinate-join.json)

### 出力を生成したWorkから、その出力を使ったWorkを引く実験（2026-12-01）

題材2で欠けた4行を調べると、初回本文にはその原文を出力したWorkが載っていた。その出力を後で使ったWorkは本文に載らず、消費側からだけでは該当する辺を引けなかった。隔離候補では、出版時に同じ消費の辺を生成側からも引けるようにした。出版66の64照会（陽性30、該当なし34）は独立した全件走査とすべて一致した。1,973本の辺を返す点照会部分は合計300.1 ms、最長48.94 msだった。索引は実DBで検査した。初回フックの配送選択への接続は未実施。[Lean実装と検査](https://github.com/momonpya/eggshell/commit/aa8f10b6)・[計測記録](https://github.com/momonpya/eggshell/blob/1c570db6/docs/candidates/producer-use-postings/lookup.json)

同じ出版で、生成側から見つけた利用範囲も原文として集めると、モデルを使わない診断では題材2・3とも7/7件に届いた。ただし、本文にまだ出ていないWorkが利用した範囲だけに限っても、原文だけで139,682文字・137,975文字を使い、120,000文字枠を超えた。実フックの配送実績は引き続き題材順に4/4・6/7・3/7件。次は生成側から見つけた原文を既存の抽出と同じ予算で選び、出典付きの最終本文で確かめる。[原文の費用と照合結果](https://github.com/momonpya/eggshell/blob/468e1149/docs/candidates/code-span-citation-ranges/crossing-uses.json)

### 同じ新規seedで引用範囲を復元し、初回配送が5/18件から13/18件へ改善（2026-12-01）

バッククォートで囲まれたファイル名と行範囲を、索引作成と配送選択で同じように読み取る隔離候補を作った。元のseedでは回答が範囲を引用していても、索引に残るのはMarkdownのリンク先に指定された開始行だけだった。候補では出版66の検証済み支持辺が覆う必要項目が0/18件から15/18件に増えた。同じ私有利用記録の再生修正を入れた2実行体で比較し、製品コードの差は引用の読み取りだけと確認した。

同じDBと質問を使った新規クライアントの初回フックで、題材1は1/4→4/4件（14.053秒）、題材2は3/7→6/7件（13.946秒）、題材3は1/7→3/7件（14.158秒）。意味検索はすべて完了した。分母は各質問に必要で元のDBにある原文で、題材間で共通する項目を含む。今回は一つのseedから独立した3問を照合した。回答で履歴を増やす2周の比較、回答品質、fresh比の総トークン削減率と並行性能は未測定。[対照実験の受領記録](https://github.com/momonpya/eggshell/blob/d2a34b19/docs/candidates/code-span-citation-ranges/paired-hooks.json)

題材3で選ばれたWorkから引用済みで未配送の原文698行をすべて追加する診断では3/7→5/7件まで回復するが、本文は153,495文字となり120,000文字枠を超えた。題材2で未配送の4行は、同じseedの支持辺には含まれず、消費の辺がそのうち1行を指す。索引の被覆と実際の配送の差を追い、この結果だけで本体に採用しない。[原文と費用の診断](https://github.com/momonpya/eggshell/blob/e984791a/docs/candidates/code-span-citation-ranges/missing-evidence.json)

### 新規LLVM seedで題材1の初回配送は1/4件（2026-12-01）

空のDBと新規チャットから同じ候補でseedを取得した。64件の操作はすべて保存したWorkと対応し、131回のフックにエラーはなかった。seedの消費は3,297,503トークン。出版66の原文を配送前に確認し、題材ごとに4・7・7件を評価対象に固定した。通常のwarmでは日誌の再生が60秒で打ち切られた。同じ再生器を保守用の期限で実行すると86.27秒で完了し、元の出版は不変だった。その後のwarmとdoctorは成功した。[新規seedと準備の記録](https://github.com/momonpya/eggshell/tree/bbc01ccc/docs/candidates/selected-file-name-supplement)

題材1の初回フックは11.446秒で意味検索を完了した。4件のうち実際に届いたのは末尾の言語警告のみ。65所有者すべてが採点され、必要な原文を持つ3所有者も本文のWorkグラフに入った。一方、シナプス探索は完走せず、691件の事実を調べた時点で実際の推薦は0件だった。別途取得した引用ブロック22候補も本文に追加されなかった。採用条件の98%に届かず、今回の比較で題材の回答モデルを呼んだ回数は0回。fresh比の総トークン削減率と回答品質は未測定。[本文と各段階の記録](https://github.com/momonpya/eggshell/blob/360a0867/docs/candidates/selected-file-name-supplement/new-seed-first-hook.json)

Workの抜粋ですでに表示した行もファイル選択の根拠に含める候補を同じ出版で比較した。由来付きの原文50行を追加できたが、同じ3項目が落ち、11.624秒で1/4件だった。追加行数を採用理由にせず、この候補は保留する。[同じ質問・出版での比較](https://github.com/momonpya/eggshell/blob/f6c79d97/docs/candidates/visible-work-file-rows/first-hook.json)

### 固定したLLVMの初回フック6件で必要原文36/36件（2026-12-01）

同じ6出版・同じ質問に対し、1周目は題材別に5/5・7/7・5/5件、2周目は5/5・7/7・7/7件の必要な原文を配送した。実フックは8.980〜18.522秒で、意味検索は6回とも完了した。1周目の題材3には、当該出版で原文の揃わない項目が別に2件あった。比較元の34/36件に対して、配送済みのファイル・指紋・行・原文および読み取りの出典を全件突き合わせ、共有原文の欠落は0件。位置として渡した区間列も一致した。初回4件ではシナプス探索が上限に到達しており、この結果を別のseedや並行負荷に一般化する検査は残る。[6件の本文照合と原文比較](https://github.com/momonpya/eggshell/tree/7257723c/docs/candidates/selected-file-name-supplement)

既存のWorkと引用を選んだ後、選ばれたファイルの同じ指紋に属する未配送行だけを残り枠で追加する。ファイル内の全候補が入らない場合、現在の質問が推薦したWorkの出力から直接つながる処理範囲を独立に入れられる。検証用の候補を固定し、空のDBと新しいチャットでgpt-5.6-luna／xhighのseed取得を開始した。採用の判断には、新しい出版での配送の監査と、題材1〜3の両周で同条件・同反復数の総トークンと回答品質の比較が残る。

### 別のWorkの出力から元コードを引く候補（2026-12-01）

別のWorkが観測したオプション名から、同じ出版内で一意に対応する識別子と処理範囲を引く索引を実装した。題材2の4行は両周とも初回本文に届き、6/7件から7/7件に改善した。一方、その索引で見つけた範囲の配送枠を先に確保すると、2周目の題材1で1項目、題材3で2項目が押し出された。計33/36件で、前候補の34/36件を下回った。意味検索は6回とも完了し、実フックは8.676〜18.569秒。総トークンと回答品質は未測定。採用は見送った。[候補と6段階の受領記録](https://github.com/momonpya/eggshell/tree/06e46144/docs/candidates/work-option-postings)

### 引用された処理を原文の範囲として選ぶ候補（2026-12-01）

同じ6出版で初回に届いた必要原文が32/36件から34/36件（94.44%）に増えた。1周目の題材1・2・3は5/5・6/7・5/5、2周目は5/5・6/7・7/7。全件で意味検索が完了し、フックは8.439〜18.464秒。第2周の題材3では、シナプスが指した1行の引用が、それぞれ保存済みの処理範囲の入口だった。実際にその範囲の全行を選んだときにだけ選択器が根拠として数えると、構文検査で出力を作らない分岐とフロントエンドのジョブ構築が新たに届いた。順位を後続行に渡すだけの候補では両方とも未配送だった。全6段階で同じ出版・質問・推薦順・候補所有者・利用可能な原文索引を照合した。[実装と6段階の受領結果](https://github.com/momonpya/eggshell/tree/ea3bd837/docs/candidates/cited-block-entry)

残る2件は、両周の題材2で欠けた同一の4行。初回の題材2ではシナプス探索が途中で打ち切られ、2周目は321件の推薦が得られたが、この4行を含むブロックに直接の推薦がなかった。この候補の総トークン・回答品質・並行性能は未測定。[原文と推薦位置の照合](https://github.com/momonpya/eggshell/tree/b3e42e02/docs/candidates/canonical-render-ablation)

### 出典の費用を実際に選んだ読み取りに合わせた候補（2026-12-01）

同じLLVMの6出版で、各チャットの初回フックが届けた必要原文は21/36件から32/36件（88.89%）に増えた。1周目は題材順に5/5・6/7・5/5件、2周目は5/5・6/7・5/7件。フックは8.639〜18.115秒。対照は6段階すべてで以前の実チャットの初回本文をバイト単位で再現した。比較した両条件の推薦順・候補所有者・参照可能な原文索引も各段階で一致した。従来は1行を選ぶだけで同じファイルの未選択の読み取りまで出典費用に含めていた。候補では、選んだ行が使う読み取りだけをファイル内で1回ずつ数える。[実装と6段階の比較](https://github.com/momonpya/eggshell/tree/da8c31c2/docs/candidates/selected-source-origin-costs)

未配送の4件は題材2の同じ4行が両周で1件ずつ、2周目題材3の2項目。位置情報の表現をさらに5,667バイト縮めた候補でも、2周目の題材2・3は6/7件・5/7件のままだった。どちらの候補も回答モデルでの総トークン比較は未実施で、採用は保留中。[位置情報をまとめた候補の実測](https://github.com/momonpya/eggshell/tree/accdb02b/docs/candidates/grouped-source-positions)

### LLVM seedの再warmと新規チャットでの復元（2026-12-01）

同じ回答が引用した複数の範囲を再処理すると、列挙順によって以前と異なる範囲に同じ利用イベントIDが付いていた。回答の出現と引用した原文範囲で識別する候補では、以前失敗した出版69のコピーでwarmが39.881秒、再warmが0.123秒で完了し、原本のheadは一致した。doctorで有効1,639窓、欠落・無効ともに0件。新規チャットの題材1では5/5件が8.583秒で届き、正常に準備できた同じseedで過去の実チャットに渡った119,924バイトと一致した。利用索引の回帰試験は成功。別の2試験は対照・候補ともに原文区間を出版していないfixtureで停止した。[再warmの修正・検査結果](https://github.com/momonpya/eggshell/tree/72e40f8f/docs/candidates/synapse-replay-conflict)

### LLVMの同一seedから始めた6チャットの初回配送（2026-12-01）

候補版では1周目が題材順に5/5・6/7・5/5件、2周目が5/5・0/7・0/7件。各チャットの開始時にDBに存在した必要原文を分母とし、実際に渡った本文で21/36件（58.33%）を確認した。所要時間は8.477〜18.226秒で6件すべてが30秒以内だった。最終2チャットのシナプス探索は完走し、それぞれ321件・335件を推薦した。履歴の増えたDBで、推薦から必要原文の配送に至る経路に欠落が残る。[各チャットの配送記録](https://github.com/momonpya/eggshell/blob/6ae6a385/docs/candidates/initial-source-block-delivery/r0-initial-deliveries.json)

2周目の題材2の出版115で、凍結した必要原文65行がすべて索引にあった。シナプスは60行を直接参照し、選択器の全候補を合わせると7件全部に届いた。最初の予算付き選択で0/7件になり、最終本文も0/7件だった。DB・質問・推薦321件の順序・入場結果を一致させ、描画で共有ファイル行から元観測の表現に切り替えると、20.164秒で6/7件が実フック本文に入った。元観測の文字区間を共有原文の選択肢に追加するだけの別案は、本文が114,134バイトすべて一致し、0/7件だった。これは1つの出版での切り分け結果で、どちらも本体への採用判定は未了。[選択前後と実フック](https://github.com/momonpya/eggshell/tree/ef5d4040/docs/candidates/canonical-render-ablation)・[追加案の対照](https://github.com/momonpya/eggshell/tree/f9bbb2ea/docs/candidates/source-rows-for-output-spans)

2周目の題材3は両方の記憶あり条件で完走した。候補は2,108,632トークンで、開発版1,927,589に対し9.39%増。freshは5,067,057トークンを観測した時点で実験の上限に達し、最終回答と確定消費を取得できず、fresh比は未確定。[総トークンと盲検評価](https://github.com/momonpya/eggshell/tree/77bdbb26/docs/candidates/initial-source-block-delivery)

### LLVM 2周目の題材2では、トークン削減と必要原文の配送が乖離（2026-12-01）

出版115の候補は実フック17.780秒で114,134バイトを渡し、完全な必要原文は0/7件。開発版も0/7件だった。候補は52,753トークン、freshは3,062,855で98.28%削減。候補はツールを使わず、既存のlitテストを重ねて提案した。freshは設定ファイルのtargetがcc1に反映される別の境界を調べた。開発版の完走は363,095トークン。最初の事前検査の不整合で中断した開発版試行は消費不明で、開発版の全試行合計は確定しない。次の題材3に使う出版116では最終回答と質問が保存されており、必要原文は7件。[総トークンと受領記録](https://github.com/momonpya/eggshell/blob/b800a486/docs/candidates/initial-source-block-delivery/r0-pass2-topic2-pair.json)・[盲検評価](https://github.com/momonpya/eggshell/blob/b800a486/docs/candidates/initial-source-block-delivery/r0-pass2-topic2-review.md)・[次の出版の検査](https://github.com/momonpya/eggshell/blob/5d2fb6c2/docs/candidates/initial-source-block-delivery/r0-pass2-topic3-input.json)

この候補の実チャットではシナプス探索が完走し、321件の提案と145組の根拠の束を得た。同じ索引・推薦順・質問・文字数枠で、これらの探索結果を描画へ渡す3引数だけを取り外した隔離版を実行した。原文行の索引と直接引用の経路は両方で利用でき、初回本文は114,134バイトすべて一致した。この条件で引数の有無による配送差は0。原文行の表現と選択の影響は未分離。[比較の入力と結果](https://github.com/momonpya/eggshell/tree/f59878ab/docs/candidates/synaptic-render-ablation)

### 履歴追加後の題材2で原文が落ちた段階（2026-12-01）

1周目の題材2について、seedの出版69と、題材1の履歴が加わった出版81で、実際に渡した初回本文を再現した。どちらも必要な7件すべてが候補の原文範囲にあった。出版81では最初の予算付き選択で `Driver.cpp` の2570〜2573行が落ち、最終本文は6/7件だった。どの候補との競合で落ちたかは未確定。完走した候補4チャットでは、シナプス探索が608〜684件の事実を読んで打ち切られ、この経路から採用された提案はすべて0件だった。引用から原文を足す別の経路は動作していた。[選択前後の原文](https://github.com/momonpya/eggshell/blob/41db16e5/docs/candidates/initial-source-selection-receipts/topic2.json)・[4チャットの受領記録](https://github.com/momonpya/eggshell/blob/41db16e5/docs/candidates/initial-source-selection-receipts/actual-synapses.json)

2周目の題材2で、旧事前検査が読み取り専用プロファイルと空の私有索引を使い、実チャットと異なる本文を予測した。この比較を中断した最初の試行では最終トークン数が不明。DBの書き込み権限と準備済みの私有索引を複製した事前検査では、開発版の実チャット本文94,364バイトが独立した2回とも一致した。実際の開発版の初回配送は0/7件。既決の4段階については両条件計8件の初回本文に相違はなかった。[プロファイルと本文の照合](https://github.com/momonpya/eggshell/blob/fb179f9d/docs/candidates/initial-source-block-delivery/r0-reader-comparison.json)

### LLVM 2周目の題材1と、1周目の題材2で残った欠落（2026-12-01）

出版104を使った2周目の題材1は、実チャットの初回本文に候補が5/5件、開発版が3/5件を配送した。候補の完走時は12.10秒、199,202トークン。診断ビルドを同時に走らせて中断した試行で少なくとも281,845トークンを消費しており、合計は481,047以上。freshは3,315,419、開発版は223,966トークンだった。候補のfresh比削減率は最大85.49%。ブラインド評価では、候補と開発版のどちらもfreshが指摘した引数順序の問題を追究しなかった。次の題材2に使う出版115には必要項目が7件ある。[3条件の実測](https://github.com/momonpya/eggshell/blob/8d41b141/docs/candidates/initial-source-block-delivery/r0-pass2-topic1-pair.json)・[回答評価](https://github.com/momonpya/eggshell/blob/d3f97a79/docs/candidates/initial-source-block-delivery/r0-pass2-topic1-review.md)・[出版の検査](https://github.com/momonpya/eggshell/blob/cc80ff6d/docs/candidates/initial-source-block-delivery/r0-pass2-topic2-input.json)

1周目の題材2で欠けた4行は、履歴追加後も推薦1位のWorkから1本の辺で到達できた。引用済み原文の引数から同じ親Work配下の別ファイルの識別子を引く候補も試した。41行を加えても欠落は残り、合計120,487文字で配送上限を超えた。この候補の実装と否定結果を実験ブランチに保存した。[Work上の到達経路](https://github.com/momonpya/eggshell/blob/9ada4481/docs/candidates/initial-source-block-delivery/r0-pass1-topic2-graph-path.json)・[4条件の再生結果](https://github.com/momonpya/eggshell/tree/ab1bde69/docs/candidates/cited-work-operands)

### 新規チャットの初回本文でLLVMの保存済み原文17/17件を確認（2026-12-01）

warm時に保存した原文範囲を、推薦された回答の引用と、すでに原文に現れた質問の識別子から引く候補を実フックに接続した。LLVM seedの出版69を各題材ごとに独立した新規チャット2つから照会し、必要な原文が題材順に5/5・7/7・5/5件、初回本文に入った。元のseedに完全な原文がない2項目は分母に含めていない。6回とも意味検索が完了し、8.415〜9.042秒、同一題材の本文はバイト一致した。[6回の実測](https://github.com/momonpya/eggshell/blob/9e0cbb09/docs/candidates/initial-source-block-delivery/first-hooks.json)

同じseed・質問・Luna/xhighで題材1の1周目を3条件で実行した。cached inputを含む入力と出力の合計は、freshが1,717,494、開発版が746,505、候補が462,758トークン。候補はこの1組でfresh比73.06%、開発版比38.01%少なかった。実際の初回本文に含まれた必要根拠は開発版3/5件、候補5/5件。両条件とも25フックがすべて完了した。両周の反復比較と回答品質、共有DBでのチーム負荷は検証中。[3条件の実測](https://github.com/momonpya/eggshell/blob/97f39fef/docs/candidates/initial-source-block-delivery/r0-pass1-topic1-pair.json)・[事前に固定した比較条件](https://github.com/momonpya/eggshell/tree/f228555b/docs/candidates/initial-source-block-delivery)

題材1の候補の実行後、DB内で11回のツールの開始・終了が対応し、全11件のWorkと出力、最終回答と質問の保存を確認した。元seedからの出版履歴を検査し、題材2用に出版81を固定した。[次の比較に使うDBの監査記録](https://github.com/momonpya/eggshell/blob/26bd4f71/docs/candidates/initial-source-block-delivery/r0-pass1-topic2-input.json)

題材1の履歴を加えた出版81で題材2を実行した。初回本文の必要根拠は候補6/7件、開発版4/7件。候補はテストの期待値を配送したが、既定のツールチェーンのtripleを返す実装4行が欠けた。同じ質問のseed単体での結果は7/7件だった。総トークンはfresh 3,876,688、開発版197,272、候補310,671。候補はfresh比91.99%減、開発版比57.48%増だった。回答にはprivateメソッドをpublicとした誤りもあった。この比較は1組で、候補は未採用。[受領記録](https://github.com/momonpya/eggshell/blob/5919a200/docs/candidates/initial-source-block-delivery/r0-pass1-topic2-pair.json)・[回答の照合](https://github.com/momonpya/eggshell/blob/d7edcfa4/docs/candidates/initial-source-block-delivery/r0-pass1-topic2-review.md)

同じwarm済みseedを2・4・6・8個の新規チャットから同時に照会した。すべての初回フックが意味検索を完了し、各質問についてDBにある必要原文をすべて配送した。最後の応答まで順に9.48・10.71・12.88・14.71秒。8同時の計測対象プロセス合計RSSのピークは約3.67 GiB。10同時はこのMacで未測定。[並行実測](https://github.com/momonpya/eggshell/blob/d7edcfa4/docs/candidates/initial-source-block-delivery/concurrent-first-hooks.json)

初回の反復で1周目の3題材を完了した。題材3の初回配送は候補5/5件、開発版1/5件。候補は1,554,976トークンでfresh比66.13%減、開発版比5.01%増だった。履歴を蓄積しながら実際に回答した1周目の候補の配送率は合計16/17件（94.12%）。2周目の入力に固定した出版104には、元のseedに存在しなかった題材3の必要原文2件も保存されており、この時点での題材3の分母は7件になった。[3条件の比較表と回答品質](https://github.com/momonpya/eggshell/tree/f4128779/docs/candidates/initial-source-block-delivery)・[2周目の入力監査](https://github.com/momonpya/eggshell/blob/f4128779/docs/candidates/initial-source-block-delivery/r0-pass2-topic1-input.json)

### LLVM seedの原文範囲の索引と、実配送との差（2026-12-01）

プロジェクトDBの warm 時に、指紋付きのファイルで連続して観測した原文のまとまりを索引に保存する候補をpushした。読み手は同じ出版に固定した索引から、引用や質問の手掛かりを含む範囲を引ける。4,940行のLLVM seedで索引は34,807バイト、原文キャッシュの構築は425 ms、再warmは99 msだった。3題材とも引用・質問の各経路で独立した全走査と同じ行集合を取得した。小規模な試験では更新前からの読み手、別の指紋、更新中断後の再構築も検査した。[候補実装・取得結果](https://github.com/momonpya/eggshell/tree/b957f8e8/docs/candidates/prepared-source-blocks)

同じseedの実フックでは、原文範囲の見出しを短くしても題材順に4/5・7/7・4/5件（合計15/17）を配送し、8.394〜8.824秒だった。未配送の2件は、新索引の範囲を使った別の照合で両方とも復元できた。題材3では両経路を単純に足すと120,564文字となり、上限を564文字超える。新索引から取得した原文をフックの予算内で実際に配送する検証と、両周の回答トークン比較が残る。[実フック](https://github.com/momonpya/eggshell/blob/b957f8e8/docs/candidates/prepared-source-blocks/caption-hooks.json)・[補完時の文字数と根拠](https://github.com/momonpya/eggshell/blob/b957f8e8/docs/candidates/prepared-source-blocks/caption-projection.json)

### 実フックの選択漏れと残量を使った補完（2026-12-01）

同じLLVM seedで、実フックの選択器が受け取った原文範囲の和集合は17/17件を含み、選択後・配送後はともに12/17件だった。修正候補では、選択済みの原文を保持し、未配送の引用または一部が届いた観測に対応する候補を残量で補った。最終出力に残る位置情報、グラフ、鮮度表示を含めて予算を検査した。[段階ごとの原文監査](https://github.com/momonpya/eggshell/tree/19b0dc728b79235a1257ce48e49d56962b5d7225/docs/candidates/selector-range-receipts)

独立した新規チャットで各題材を2回ずつ実行した。題材順に4/5・7/7・4/5、合計15/17（88.2%）で、反復の本文はバイト一致した。所要は8.299〜8.986秒、字句フォールバック0件。前候補で欠けていたキャッシュキー（題材2・3）とclang-cl再解析（題材2）が届いた。題材1の入力言語判定と題材3のCompile境界は未配送。各本文は約10〜14KB増えた。98%、2周の実回答の総トークン比較、並列時の性能はこの候補で未達または未測定。[比較記録と候補コード](https://github.com/momonpya/eggshell/tree/17817c9350ceda1b5a983b01e09cb173332c0d33/docs/candidates/complete-cited-observations)

保存原文のまとまりを補う追加診断で題材3のCompile境界を復元できたが、全候補を足すと124,679文字で12万文字枠を超えた。題材1は同じ手法では改善せず、この診断を実配送の件数には加えない。[原文照合と必要容量](https://github.com/momonpya/eggshell/tree/0d0e589955890a0d639033b4652a689e69fe5382/docs/candidates/source-block-completion)

### 同じLLVM seedでの引用範囲の修正と実配送（2026-12-01）

新しいチャットで、題材ごとに対照と候補の実フックを各2回動かした。出版と配送で同じ引用範囲を読む候補では、DBにある原文の初回配送が題材順に3/5・4/7・1/5から4/5・5/7・3/5へ改善した。合計は8/17から12/17（70.6%）。全12回で意味検索が完了し、候補は8.139〜8.729秒。題材2でclang-clの再解析、題材3でCompile境界が新たに落ちており、全体の目標98%には届いていない。[比較の実測とフック本文の指紋](https://github.com/momonpya/eggshell/blob/ee75099550e0c03a121dd315d22d8ad154d681cb/docs/candidates/citation-label-ranges/initial-delivery.json)

同じグラフの支持辺を全件検査すると、保存した引用が必要範囲全体を覆う項目は0/17から13/17へ増えた。実際に届いた原文と同じ主張を支える他の全範囲を無料で追加できたと仮定しても、上限は14/17だった。2周にわたる回答品質・総トークン削減率は未測定。候補は隔離したまま保管する。[候補コードとオフライン診断](https://github.com/momonpya/eggshell/tree/ee75099550e0c03a121dd315d22d8ad154d681cb/docs/candidates/citation-label-ranges)

### 新しいLLVM seedの保存と題材1の初回配送（2026-12-01）

空のプロジェクトDBから `gpt-5.6-luna / xhigh` でseedを取得した。取得費用は入力＋出力3,584,131トークン、フック137回、失敗0件。67件のツール呼び出しについて入力とフックが受け取った出力が保存済みWorkと原文に一致した。配送前に照合した実装上の根拠は題材順に5/5、7/7、5/7件。題材3の2範囲は完全な原文を確認できず、このseedの配送分母は17件となった。[保存監査と固定した根拠](https://github.com/momonpya/eggshell/blob/a04ff6f8b40aa1aa26a949baf27fd6d06ffab84b/docs/candidates/llvm-delivery-cohort/seed-result.json)

同じ出版をwarmし、独立した読み取り専用クライアント2つで題材1を照会した。意味検索は両方で完了し、原文を確認できた項目は3/5件、所要時間は7.571秒と7.342秒、配送本文はバイト一致した。入力言語の判定を含む元観測が本文から外れ、末尾の警告は元観測の必要範囲の途中で切れた。このseedでの両周の回答・総トークン比較は未実施。[候補コードと実フックの記録](https://github.com/momonpya/eggshell/tree/ccb530f0c7132d0a0229e7a8271b271d5ac2fb99/docs/candidates/llvm-delivery-cohort)

### 複数の共有DBを新しいチャットから読む試験（2026-12-01）

読み手が新しいベクトルを私有キャッシュに用意しても、共有側に古い行列が残ると、現行版の採点器は共有側だけを調べて字句検索に戻った。同じLLVMのClang・LLDの原文を別々のプロジェクトDBに出版し、読み手の初期状態を毎回戻して確認した。必要な行を各DBの共有・私有の順で探す候補では、Clang単独3/3、LLD単独5/5、両DBは読み順を替えても8/8が初回本文に届いた。現行版は3/3、0/5、両順とも0/8だった。各条件2反復に加え、DBの書き込み権限を外しても同じ結果を得た。候補の実フックは12件すべて意味検索が完了し0.731〜1.857秒。読み取り前後で共有DBの全58ファイルがバイト一致した。LLVM題材1〜3の両周での回答品質・総トークンと、同時利用時の性能はこの試験の対象外で、変更は候補ブランチに置いた。[試験器・受領記録・配送本文](https://github.com/momonpya/eggshell/blob/06b2ae7bea65ea2d6ff320c2f60ba51ee9e98056/docs/candidates/project-projection-reads/README.md)

### ローカル判断器で消費の辺を再採点した結果（2026-12-01）

候補の実装、Leanの試験器、実際の配送本文をコミット [8023a881](https://github.com/momonpya/eggshell/tree/8023a88169b22121e9c2b6d236c0a6bb026fe8b6) に保存した。空のプロジェクトから作った同一のseedで、遮断と再開のどちらの計測記録が必要かを別々の新規チャットで尋ねた。関連する過去の操作を起点に含めると、実フックで消費の辺2本が候補に入った。日本語対応のLaya Multilingualによる関係の再採点は158・162 ms。モデルありとグラフだけの配送本文は2問ともバイト一致し、必要な番号と反対の操作の番号が両方とも届いた。必要な番号だけが届いたのは0/2。LLVMの回答品質と総トークン削減率は未測定。通常の配送への採用は見送った。[実験条件・保存とwarmの不具合・配送記録](https://github.com/momonpya/eggshell/blob/8023a88169b22121e9c2b6d236c0a6bb026fe8b6/docs/candidates/synapse-decision/README.md)

### 開発ブランチの通常ビルド（2026-12-01）

実装コミット `635ee18f513930a24c563f4e52fc1c00e66bb0f6` で、実フックのシナプス記録、出版、ベクトル検索、原文の選択と配送を通常の `lake build eggshell` に接続した。Lean 4.33.0でビルドし、小規模DBを読み取り専用にした新規チャットから1問を実行した。

| 条件・測定対象 | 実測 |
| --- | --- |
| 保守作業6件を保存したDBの明示warm | 3,416 ms。検索51/51窓、focus 49/49窓が有効 |
| UserPromptSubmit開始からstdoutをflushするまで | 1,516 ms（1件）。うち意味検索1,426 ms、字句フォールバック0件 |
| 配送された本文 | 32,864バイト。対象作業の入力条件と結果2/2を含み、残り5作業の条件・結果も含んだ |
| グラフの受領記録 | advisory 7件、completed 0件。シナプス索引への照会13件、提案0件 |

本文のSHA-256は `fa0bfb1b9263b02c582f0c1ef3eb466632b7d22d80db90e38901ae13f67c1763`。このコミットでのLLVM両周、fresh比総トークン削減率、並列時のp99は未測定。後期隔離版のLLVM記録は題材順に4/5・7/7・4/6で、独立した新規チャットで再現した。[当時の実行条件と結果](https://github.com/momonpya/eggshell/blob/4df1a70f0dd2b4c9de26fa9369fb72aeb451b500/docs/candidates/citation-read-scope/README.md)

### 隔離版での検証記録

目的は未達。実用品を先にし、互換性より単純な構造と性能を優先する。本体採用0、回答を蓄積する両周0/6、matched総token/品質比較0/18。この三つを検索だけの反復や部品試験で埋めない。

利用者の直近の依頼は「まず効果を確かめる。採点は診断で1回2分を目処にしてよい。必要根拠をできるだけ配送し、不要な配送量を減らす」。診断の120秒を製品フック30秒の緩和としない。[Leanの読取基盤](docs/candidates/history-navigator/README.md)には検索、一覧、原文ページ、既存の依存/引用/利用辺の追跡、読了原文の選択がある。未読・別receipt・範囲外・書込を拒否する。これは製品への採用済み機能ではない。試した0.8B/1.2Bの判断器は不合格で終了し、モデルやpromptを同じ題材で巡回させない。

[受理済みseed](docs/practical-runtime/complete-delivery-cohort/README.md)の受領済み57件の引数・応答はDBと全件一致した。未取得のno-outputの2行と、受領後の保存欠落は別である。同じsnapshotで配送前に凍結した必要原文は題材1/2/3で5/7/6件。[現行対照](docs/candidates/project-query-receipt/README.md)の実配送は2/5・6/7・5/6＝13/18、[引用範囲の隔離修正](docs/candidates/citation-read-scope/README.md)は4/5・7/7・4/6＝15/18。題材3の悪化を隠さず、どちらも98%達成としない。

[原記録の指紋から座標を回復する隔離候補](docs/candidates/recorded-content-recovery/README.md)を検査した。一般的なパス候補のディレクトリに対する例外が正常ファイルまで破棄していた不具合を分離し、元Outcomeの2ファイルの指紋と元本文から154 aliasを回復した。歴史上のheader、原文、Workの認定は変更しない。質問/正解を使わない管理用の回復は全体1,312ms、索引への出版42,712ms、通常shared warm89,222ms。これらを検索速度や差分出版の成功に読み替えない。

同じ凍結項目・snapshot・質問・12万文字枠で、通常の登録フックを各2独立chatから実行し、各反復とも4/5・7/7・4/6＝15/18だった。全6意味検索は完了し、未完了通知0、反復本文SHA一致、5,521〜6,958ms、関連RSS標本最大2,506,368KiB、全サービス終了/残存PID0。座標回復は配送を改善しなかったので採用しない。これは検索の反復であり、回答モデルの両周ではない。

残る題材1 input-language-predicate、題材3 syntax-only-compile-cutoffとfrontend-job-constructionは候補の和集合にはあり、最終選択で落ちる。題材1の定義は実本文にもないので、表示だけの問題ではない。原文の全受領、座標回復、グラフ上の到達、予算内の最終選択、実配送を区別する。新consumer runtimeに一致するseed取得監査をまだ添付していないことを、元seedの受理や固定snapshotの比較と混同しない。

終了した座標回復候補の実行体・DB・cache等8,659項目、1,240,744,970論理bytesを削除した。archiveは作らず、原典と現行対照/親候補のSHA、削除後のnative closureを確認した。記録と重複のない実本文は上記候補文書に残す。保持している選択入力は次の診断に使う現用データであり、退役したDBの再利用を要求しない。

[完全な条件分岐の追加](docs/candidates/conditional-frames/README.md)も一度のnative再生で不採用とした。実入力の7,097原文行から537範囲、348追加offerを作ったが、新offerの選択0で、独立した利用可能性の監査も4/5・7/7・4/6のまま。元の選択ID列、原文費用、cue重み、上限は全3題材で再現/保持した。ConstructJobの条件と両分岐5行は有効なofferになり、選択後の追加費用117文字・正のgainがあるが、他の範囲が先に枠を埋めた。保存・座標・範囲を追加するだけでは、現在の採点で必要原文を選べない。この案の係数/枠を調整せず、実フックや回答モデルは呼ばなかった。13対照と範囲の境界証明を記録し、終了source/build/cache等1,230項目・267,807,521論理bytesと未使用2 moduleを削除した。実行したLean source/SHAを検査記録に残し、原典・保持製品のSHAとnative closureは不変。

[履歴判断器の全文保持と構造化操作](docs/candidates/history-workspace/README.md)をLeanで隔離実装した。旧制御の既読80文字への縮退と再読の二重加算を除き、固定snapshotの全読了原文とreceiptを保持する。通常回答を選択完了として受理しない。原文座標・費用・権限・context上限のnative検査とkernel検査は通った。ただし関連性の証明ではない。同じ固定1.2Bモデル、未使用3課題、旧1→候補1→候補2→旧2で比較し、旧は選択終了0/6、候補は終了6/6だが正しい根拠の選択0/6だった。無関係なowner、別環境、依存先の欠落が両反復で再現した。候補16,407〜25,037msで、1件は事前25秒の上限も超えた。判断器の総入力+出力は旧12,798、候補53,268token、全要求のusageを捕捉した。これは回答モデルのtoken削減率ではない。この構成は不採用、LLVM/回答モデル呼出0。終了source/build/cache/model約1.74GB分と不要な旧seed派生cache約0.74GB分を削除し、原典/保持製品SHAとnative closureは不変。以前の棄却を取り消したり、同じ課題へmodel/prompt/制限を合わせ直したりしない。

[原文を末尾まで保持した全頁採点](docs/candidates/complete-judgment-domain/README.md)では、以前の短片入力11/18に対し、採点前の和集合に18/18を保持できた。同じ0.6B reranker・質問で271頁を採点し、115.2〜118.7秒で全点数が返ったが、12万文字の本文案は1/5・6/7・5/6＝12/18。8千/1.6万/3.2万/6.4万/12万の全事前固定枠を報告し、必要根拠を残した配送量削減は確認できず不採用。正解を使う診断だけなら、同じ頁から全項目を12,584 / 21,159 / 21,097文字に収められた。予算内に入ることと自力で選べることは別である。既知の数値消費874,397tokenに加え、初回30秒失敗の全消費は不明。回答モデル呼出0で、総token削減率ではない。終了済み実験等約1.27GBを削除し、原典/保持製品は不変。

[既存原文接続の次数正規化した拡散](docs/candidates/advisory-diffusion/README.md)も固定1候補で検査した。追加モデルなし、restart 0.5/32反復を先に固定し、元の原文・前提・費用・両上限を保持した。全3問で選択offerは変わったが、独立照合は4/5・7/7・4/6＝15/18のまま。準備11ms、拡散80〜82ms、候補選択329〜340msであり、全3問のnative guard 13,411msやフック時間とは区別する。事前条件に不合格で終了、実フック/回答モデル呼出0。不要な実験等約129MBと候補2 moduleを削除した。既存Factの向き/辺種別を全て復元した試験ではなく、3辺全体が無効という結論にはしない。

### 引用と後続の操作は、今回欠けた原文を指していたか

候補の[採点時の記録](https://github.com/momonpya/eggshell/blob/4df1a70f0dd2b4c9de26fa9369fb72aeb451b500/docs/candidates/citation-read-scope/trace/signals.json)では、題材1の入力言語判定を含む所有者からは204候補中0件を選択した。題材3のCompile境界とConstructJobでは同じ所有者の別の範囲から各252件、38件を選んだが、必要範囲にはグラフによる直接加点がなかった。各質問でグラフ加点を受けた束は全5,781件中2,124〜2,215件ある。粗い所有者の到達率だけでは、この取り違えを検出できない。

受理済みLLVM seedと同じ18項目を再検査した。原回答9,660文字は復元後のSHA-256が `5a6ad3552bdcc0f2975a028eceeec1d342cb35fc1d5156f4c7cb3845362a48d6` と一致する。保存されたファイル指紋と一致する原典に対し、原回答の全段落のファイル引用を製品のパーサーで展開した。順位・入場・予算の制限をすべて外しても、必要な全行を直接指すのは題材順に2/5、5/7、3/6。実配送で欠けた入力言語の判定、Compileへの切り替え、通常のConstructJob呼び出しには部分一致もなく、原回答のバッククォート内の文字列も3範囲には現れなかった。

保存した55シェル操作を受付順に照合した。各欠落の原出力を保存した操作の後に、それぞれ6、51、18操作がある。その引数と欠落行で抽出器の語が一致したものは各0件。既存の読取パーサーが範囲を確定できた30/55操作のうち、後から同じファイル・該当行を指定したものも各0件だった。陽性対照のtoolchainキャッシュキーには後続5操作で語または読取範囲が一致する。非シェル操作、パーサー未対応の読み取り、別の行を介した依存や暗黙の判断には、この検査は及ばない。

隔離したLeanの[検査器](tools/research/ForwardEvidenceCheck.lean)は、フォーカスされた原文を使った操作と、過去回答の根拠を返した操作が同一のときだけ、対応する引用原文を引く。2問で同じ過去回答から別々の正しい原文を選べた。小さな保存済みfixture 3件・11照会でも独立した全探索と一致した。差分の分割・重複投入を検査した。この経路だけでLLVMの未配送3件を解決する証拠はなく、製品には組み込まない。`lake build forward_evidence_check` と `lake exe forward_evidence_check` で合成試験を再実行できる。`--citation-reach INPUT WORKSPACE` は原回答とSHA、指紋付きファイル、凍結範囲、受付順のシェル入力を読み取る。元の[凍結範囲](https://github.com/momonpya/eggshell/blob/4df1a70f0dd2b4c9de26fa9369fb72aeb451b500/docs/candidates/citation-read-scope/before-delivery.json)と[保存監査](https://github.com/momonpya/eggshell/blob/4df1a70f0dd2b4c9de26fa9369fb72aeb451b500/docs/practical-runtime/complete-delivery-cohort/seed-source-audit.json)は同じコミットにある。

3問ともテストの調査を求める。各配送本文は `clang/test/Driver/` の24ファイルの位置を示したが、3本文とも `RUN:` が0行だった。たとえばseedに5行とも保存された `default-toolchain.c` からは実行条件も期待するターゲットも届かなかった。既存の18項目は全てDriver.cppにあり、これらのテストを評価していない。18件の分母を事後変更せず、初見の課題では「実装上の判断と、それを確かめる入力・期待結果」が質問に必要なら、それぞれを配送前に凍結する。[実際の3本文](https://github.com/momonpya/eggshell/blob/4df1a70f0dd2b4c9de26fa9369fb72aeb451b500/docs/candidates/citation-read-scope/bodies.json)

## 次の順序と停止規則

1. 履歴へのアクセス不足と、判断・最終選択の不足を分ける。保存済みの実選択入力/原文と過去の棄却記録を先に確認し、同じ骨格を新案として作らない。重み、k、予算を同じ6セルへ合わせない。
2. 既読全文の保持、点別採点、既存の辺の拡散、直接引用と後続操作の照合を検査済み。次は同じ過去の仕事から異なる根拠を求める未使用の質問を対にする。片方では記録された操作の条件と結果、もう片方では別の原観測が答えになるものを使い、過去回答が引用していない原文も含める。正解は照会前に固定し、質問を取り替えたとき実際の本文が必要な箇所で変わるかを見る。引用済みだけに絞ると未引用の3件を失う。現在の`PreparedSourceCosts.Bound.requirements`の依存表は空なので、原記録にない参照を補って認定せず、確認できた関係だけを推薦へ渡す。以前の1.2B判断器、0.6B reranker、拡散の係数を同じ3問に合わせ直さない。
3. 製品変更は隔離する。質問に依存しない索引・原文対応・単位/費用は出版差分で準備し、固定snapshotをサービスで共有する。照会では現在の要求に依存する処理だけを行う。参照可能な位置だけを渡すことを、98%の原文配送の代用にしない。
4. 現行と候補の比較では同じsnapshot/ソース/質問/model/effort/harnessを使う。必要項目の分母を配送を見る前に凍結し、実入力本文、保存と索引完了、失敗分を記録する。改善しない候補を係数調整で何度も再試行しない。
5. 正式な回答試験は空DB・新chatのseed→題材1/2/3→2周目1/2/3を同一runtime SHAで行う。runtimeを変えたらseedから再開する。同条件・事前固定の同数複数反復で総入力+出力token（cached input/失敗分込み）、品質、期限を比較し、seed費用は別記する。配送や証明だけでは採用しない。最新AGENTSに合格するまで本体・README実績・releaseへ入れない。

## 既出の失敗を繰り返さない

| 方式 | 判断に使う記録 |
| --- | --- |
| 同名call→定義を強制依存にする | 既存ReferenceRequirementsに実装済み。commit552d673dで強制を外すと同じ診断47範囲が16→27件、脱落0。[記録](docs/optional-inference.md)。再導入を新案としない。 |
| 範囲/関数のscopeを任意の選択肢にする | [scope-alternatives](docs/scope-alternatives.md) に既存実装と実フック結果がある。新規実装の前に確認する。別seedの100%を現seedの成功値にしない。 |
| 点別の小型reranker | [grounded-judgment](docs/candidates/grounded-judgment/README.md) は13/18→10/18で不採用。判断対象の和集合にも必要原文が欠けていた。 |
| 全原文を同じ小型rerankerで採点する | [complete-judgment-domain](docs/candidates/complete-judgment-domain/README.md) は入力に18/18を保持したが、12万文字の本文案12/18、採点115〜119秒で不採用。全5枠を報告済み。原文が見えることを選択能力と読み替えず、同じ3問へ合わせ直さない。 |
| 現在のoffer/束の原文接続を拡散する | [advisory-diffusion](docs/candidates/advisory-diffusion/README.md) は固定0.5/32反復で、選択は変わるが15/18のまま。予算や係数を調整せず終了。完全なFactグラフのPPRと混同しない。 |
| 0.8B自律読取 | [history-navigator](docs/candidates/history-navigator/README.md) は読取反復の末、全3問で未選択。同じ3問の再調整を止めた。 |
| 1.2B自律読取 | [tool-qualification](docs/candidates/tool-qualification/README.md) は未使用3課題で0/3。2反復目/LLVMへ進めずモデルを削除した。 |
| 座標回復だけで必要原文を残す | [recorded-content-recovery](docs/candidates/recorded-content-recovery/README.md) は15/18のまま。取得/座標と選択を混同しない。 |
| 完全な条件分岐のofferを追加する | [conditional-frames](docs/candidates/conditional-frames/README.md) は537範囲/348追加offer、選択0、利用可能性15/18のまま。係数/枠を調整せず停止した。 |

## 目的と固定する境界

80人が1日8時間、複数版のAndroid/hypervisor/Linux、ラム/コアダンプ、バイナリ、ログ、MCP、メール、案件/FR/CR管理を扱う現場を対象にする。1人向けの段階を最終目標にせず、100万窓も最終規模にしない。数年分は実測した日次増加量から容量を引く。

コアはWorkGraph/e-classによる厳密な認定と、vector・導出/共起/利用の3辺による推薦。All、Outcome、Exact、Match、Extractの仕事と結果の意味を保ち、openCountを転送量より優先する。推薦からUnion/completedを作らない。認定は許可された全ソースに対する完全性を保ち、推薦top-Kで切らない。PageMap/GraphStoreの全件処理と重複再構成を先に除き、保存層の置換は具体的な限界と比較結果に基づく。

中心条件は、許可されたDBの固定snapshotに原文がある必要証拠の98%以上を、フック30秒以内の実本文へ含めること。題材・周・負荷別にも検査し、平均だけで悪化を隠さない。推薦は近似を許してrecallを測るが、位置/要約/過去回答の全文は原文配送の代用にしない。到達可能性や窓のrecallをこの合格に読み替えない。

Leanで実装・証明・実験制御する。必要な既存MiniLM/ONNX等の数値/OS境界は明示し、必然性のないPython/Rubyは追加しない。サブエージェントは使わない。安全性を証明できる不変読取は共有し、根拠なくlock/queueを増やさない。poolは責任分離と性能改善の根拠がある場合に候補にできる。

## 保存と共有の方針

- 論理DBはプロジェクトの共有空間。顧客・権限・案件・版のscopeと物理配置を分ける。個人DBを強制しない。私有観測や利用信号は共有へ自動混入させない。
- 各利用者の保存先は利用中プロジェクトの設定で選ぶ一つのwrite DB。他プロジェクトは許可されたread DBとしてのみ扱う。キャッシュも各プロジェクトDBのidentity・権限scope・snapshotに結び付け、読取専用DBの派生物はユーザー側のDB別read-cacheへ置く。複数DBを扱うサービスやRAM容量の共用は、この保存先・キャッシュの分離を変更しない。プロジェクトをまたぐシャード分割は導入していない。
- プロジェクト内の独立した追記領域に複数の所有者を置き、保存・準備を並行処理する。これは必須であり、単一所有者の全体queueを最終構成にしない。所有者数と利用者数は別で、各物理領域には一つの所有者を置き、プロジェクト全体では複数所有者を並行させる。同じ可変位置へ競合書き込みをさせず、照会は完全な所有者一覧と依存を含む不変の境界をpinする。[project-context](docs/candidates/project-context/README.md)は通常フック・保存workerへ、[project-cache](docs/candidates/project-cache/README.md)は準備ticketとproject共有vectorへ接続した隔離候補。[project-preparation](docs/candidates/project-preparation/README.md)は背景準備の全体直列入口を有界なshared serviceへ移し、独立準備最大3並行、80 session/16 ownerの別原文試験で最大13出版並行と全80原文の再起動後復元を確認した。通常フックと実MiniLM準備は小規模fixtureのみ。製品への採用、全hook・準備を含む80人8時間の持続負荷/準備債務、複数PC/NAS、認定索引の完全性は未達/未検証。一つのEggshellサービスが複数DBを扱える。ローカルも同じ保存契約を使う。[所有モデルと残る実装](docs/owned-project-publication.md)。
- 共有時はデータ側のサービスを通す。SMB/NFS上の同じ可変PageMapを各PCが直接同時更新することを、ローカルlock試験だけで安全と扱わない。不変segmentの保管・転送は実NASで障害試験する。
- git不要。取得したbytesをscope付き内容アドレスで保持し、観測には取得元・操作・入力依存・時系列・範囲/項目を持たせる。git/commitは任意の補助情報。外部パスやgit objectだけに原文の存続を依存させない。
- 同じbytes/埋め込み入力は許可scope内で共有し、異なる観測・版・権限の証拠は保持する。巨大入力はstreamingと範囲manifestで扱い、数行の取得のために全体を自動取り込みしない。
- 保存方針はjournal、DB、受領、索引、vector、回復記録、ログの全writeより前へ通す。MCPは既定で私有。質問vectorを共有DBへ平文付きで保存しない。読取専用DBに書かない。
- 原文・変更feedを一つにし、字句/3辺/vector/認定索引を同じ出版差分から更新する。各viewの被覆境界と未処理差分を明示し、準備の遅れを記憶なしとしない。
- 正本vectorは一つ。有界なsegment、階層router、遅延原文取得、compaction、coldからの呼戻しで全履歴のRAM常駐を避ける。Bloomと配置hashは役割がある場合だけ加える。
- 未使用だけで記憶を消さない。物理圧縮/再配置は元bytes・証拠・旧pinを保持する。明示保持方針の削除は原文不在を明示し、digest墓標だけで原文配送やcompletedが可能とは扱わない。

## 共有実用化までの契約

### A：終了・再開と耐久契約

投入ACK、元記録の出版、索引準備、配送ACKを型で分ける。取消せる背景処理と、原文/時系列/portable来歴の耐久記録を分ける。終了後のworker再起動を禁止し、queueを残して再開可能にする。終了超過だけで耐久済み生成を失敗にせず、残存processを無視して成功にもしない。

10/40/80接続のモデルなし試行で、重複再送、commit前後の停止、遅い準備中の終了/再起動を検査する。ACKした記録の欠落0、部分出版0、終了後の再spawn0を確認する。

### B：チーム共有の原典と出版

一つの実行体の共有入口、プロジェクト内の独立領域ごとの所有者、不変原文、source-change feed、全経路の保存前方針判定を接続。単一の可変headを複数所有者から上書きする方式は採らない。1/4/16プロジェクトDB×10/40/80接続、私有/共有/読取専用、MCP・SMB・gitなしツリー・一般JSON/テキストで保存と復元を確かめる。NASの検証をローカル試行で代用しない。

ローカルの実フック入口まで接続した出版候補を足場に、DB/viewごとの更新責任者、保存前のscope判定、データ側サービスの複数PC transport/認証へ進む。private journalの全Entryや配送済み情報を転送しない。保存対象のWorkには歴史上の依頼文が含まれ得ることと、質問vector/cacheを共有しないことを分ける。loopbackの成功を80人・NASの検証に代用しない。

### C：差分準備と大規模検索

原文recordの取得・出版と検証できた内容対応を結び、候補単位の和集合から原文が落ちる経路をなくす。file aliasは取得した入力bytesとの対応を確認できた場合だけ付け、MCP/JSON/一般テキストの原文保持をaliasの成否へ依存させない。シナプスの不変隣接索引と原文blockを同じ出版差分から更新し、サービスが共有する。全体再構築を出版ごとに繰り返す実装を完成としない。R40診断の分母は配送前に凍結した3/7/4項目を維持し、旧4/6/5へ戻さない。新seedは同じ定義の範囲を原文だけで改めて照合し、配送を見る前にそのsnapshot固有の分母を凍結する。題材2も段階ごとの展開数・時間を記録する。これらの前に重みを再調整しない。

グラフの隣接索引は質問によらないが、起点からの展開・現在の質問のcue・選択は質問に依存する。全てを出版時へ移すことや全起点の閉包を保存することを要件にせず、不変の準備を共有し、照会内の共通処理を一度にする。全探索で4/4へ到達できたことは到達可能性の証拠であり、シナプス設計全体の正しさや95%の実配送の合格ではない。

disk cacheの存在だけを再利用済みと扱わない。照会内の共通表は一度だけ作り、DBサービスで検証済みblockと準備済みsnapshotを共有する。検索/準備側もDBサービスに集約し、sessionを軽いclientにする。scope・元publication・view head・実装bytesで鍵を固定し、同じ準備の同時要求は一つにまとめる。容量は80接続それぞれでなくサービス全体で制限し、差分で更新する。現コードに残るcanonical payloadの全読込み/検証/復号と、bundleごとの共通表再生成を除く。契約と未検証条件は[shared-preparation.md](docs/shared-preparation.md)。

既存viewを差分入口へ統合し、router階層化、独立した完全e-class認定索引、原文の遅延取得を仕上げる。既存の通常discovery接続を二重実装せず、federation・大クラス・local Unionを含む全件依存を除く。1件/バッチ追加で過去全件列挙・再埋め込み0を実測し、準備債務が投入に追い付くことを確認する。

100万→1,000万窓、偏り、2割の後追加、複数版・複数DBを測る。100問の全件採点oracleとのrecall@Kと、3辺展開後/実配送の必要原文recallを分ける。上界は浮動小数の丸めとtieを含む健全なものに限り、近似を厳密と呼ばない。

### D：容量回収と数年の保持

compaction、圧縮、cold読出し、配置移動、バックアップ復元を検査する。生存bytes/証拠/権限と旧pinを保持し、実ファイルが縮むことを確認する。80人で原出力最大32 GB/日・8 TB/年という入力条件を起点に、実測した重複/圧縮/索引/vector増幅率で必要容量を算出する。仮想metadata試験と実payload試験を区別する。

### E：必要記憶・総token・品質

Aの後に小さい配送比較を早期実施してよいが、B〜Dを飛ばして実用化完了とはしない。空DB/new chatの新seedから、同じruntime SHA・gpt-5.6-luna/xhighで題材1/2/3、2周目を実行する。runtime変更ならseedから再開。保存/来歴/索引完了を確認し、配送を見る前にDBにある必要記憶を凍結する。中心条件は98%以上の実配送である。全6段階合計の未配送件数も併記し、従来の「高々1件」との違いを隠さない。位置だけの通知や要約を元本文の配送と数えない。

最初の候補1反復を採用の証拠にしない。現行と候補を同一snapshot/ソース/質問/model/effort/harnessで、初回/履歴あり×3題材の事前固定した同数複数反復により比較する。入力+出力総tokenにcached inputと失敗分を含め、seed費用は別記。回答品質維持とdeadlineを要する。配送量/単体試験/証明だけでは採用しない。最新AGENTSの条件に合格するまで本体・README実績・releaseへ採用しない。

### F：実務の継続検証と論文

最初から10人以上の混合実務を想定し、80接続の試験も実施する。実際の人数・期間・量を記録し、少数の試行を80人・数年の実証と呼ばない。日次増加量、被覆、再読、認定と影検証、準備債務を追う。

論文は実用化後。非検索由来Union、Exact保持、元観測の権限、鮮度境界を主定理と本番ContractAuditへ接続する。native_decide本番0件の監査を維持。認定の効果は同じ操作の再実行と依存変更対照で測り、completed=0の読解課題だけで実証しない。合同依存も未追跡分を示して測る。健全なツール規則、複数seed、保留repo、摂動、因果対照、事前固定した実行テスト/盲検評価を含む本実験へ進み、実証できた主張から投稿先・論文を決める。

## 遅延・資源・運用

UserPromptSubmitは固定したhardware/負荷profileごとにp99 <30秒。意味検索を優先し、残した時間で字句の元本文を返す。検索期限切れだけでwarmを無効にしない。通知のみは配送成功としない。前景で全DBをwarmしない。Pre/Postのp95/p99と案件累積待ちも測る。100問のrecall試験と、各profile最低1,000フックの遅延試験を分け、超過件数/最大値も保存する。

このMacでは80並列を試さず、10以上・最大16のnative clientで数秒をローカル性能の目標とする。単発6件の5〜7秒や、旧runtimeの並行結果を、現行runtimeのこの合格へ読み替えない。

関連processの集計RSSは、利用者の新しい指示により5GB以下（安全側に5,000,000,000 bytes）。監視と終了用の512MiBを残し、保護停止は4,358,524KiBとする。旧4GiB条件の試験結果は保持し、別条件として記録する。このMacの負荷検査は16接続までの軽いnative clientで行い、80接続や80回答モデルを起動しない。80人の長期利用は別の適切な環境で検証する未達の設計目標として残す。初期構築、差分、OS cacheが冷たい状態、保守並行を分ける。検証する量・hardware・未検証範囲を明記し、現在のMacへ数年分を生成しない。


保護停止は関連RSS 4,358,524KiB、ディスク空き下限は2,097,152KiB。利用者が許可した5GBの範囲を超えて緩和・迂回しない。guardの終了状態とownedPids=[]、実processの消滅を確認してから次のguardやnative入力の変更へ進む。起動しただけのtool応答を完了と取り違えない。終了済み生成物は実行記録とSHAを整理して削除し、圧縮archiveを作らない。

重い処理は一度に一つのguardで行い、実行中はそのsource/build入力を変更しない。DB・モデル・hot dataの処理に解釈実行のlean --runを使わず、native実行体を使う。metadata・filesystem・compiler・証明の制御はLeanから行ってよい。観測のtimeoutをprocessの終了と取り違えず、同じ実行handleを確認する。

全体の完了条件は未達。全要求の実証が揃うまでcompleteにしない。
