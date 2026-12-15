# 専門別のレビュアーと誤検知の台帳を加える

## 1. Status

実施中。§5の判断（2026-12-14、人間）に従って実装する。

## 2. Goal

- `pr-review-cycle`のサブエージェント段を、汎用の`code-reviewer`1体から、frontend・backend・securityの専任の
  レビュアーに分ける。差分の領域に応じて必要なレビュアーだけを独立したコンテキストで並列に動かし、観点ごとの深さを上げる。
- レビューで「対応不要」と判断した指摘のうち、ほかのPRでも再び出そうなものを台帳にためる。レビュアーが同じ
  誤検知を繰り返さないようにし、台帳から指針の不足を見つけられるようにする。

## 3. Background

- 「ループエンジニアリング」の整理（専門視点ごとのレビュアーを2体以上置く、合格/不合格のフィードバック履歴を
  ためて全AIに参照させる）と現状の運用を比べた。比較は2026-12-14の会話で行い、優先する2点として人間がこのPlanを依頼した。
- レビュアーについて
  - 観点の文書は`docs/code-review/frontend/`・`backend/`・各`security.md`に分かれているが、それを読むのは
    汎用の`code-reviewer`1体だけである。1つのコンテキストでsecurity・仕様・設計・異常系・testを
    広く拾うため、観点どうしが注意を分け合っている。
  - AGENTS.mdは「securityの問題または疑いがある場合は、対応前に`LGTM`と判断しない」と定める。最も止める力の強い
    観点なので、どの差分でも専任のレビュアーで深さを確保する。
  - Codexの最終チェックは「少数の指摘を再現して確かめる」役割であり、広い探索の段ではない。
- 誤検知について
  - 対応不要と判断した指摘の理由は、各PR本文か会話に書く（`pr-review-cycle`手順3・5）。PRをまたいで読める
    場所がないため、同じ誤検知が別のPRでまた出て、そのたびに判断し直している。
  - 人間が対応不要と判断したsecurityの指摘は、そのPlanの§5に書くが、効くのはそのPR（タスク）の中だけである。
  - 既存の規則「継続的な誤検知が判明したら指針を更新する」（各README §1）は、何度起きたかを数える記録がないため、
    「継続的」と判断する材料がない。

## 4. Current State

- `.claude/agents/code-reviewer.md`: Read・Grep・Globだけを持つ独立レビュアー。差分の領域に応じてfrontend・backend・
  documentationの入口を読み分け、securityを最初に確認する。図の確認もこのレビュアーが行う。
- `.claude/skills/pr-review-cycle/SKILL.md`: 手順2 セルフレビュー → 手順3 `code-reviewer`（LGTMまで、1段階で3回まで）
  → 手順4 Codex → 手順5〜7 修正のループ（5回まで）→ 手順8 再発防止 → 手順9 人間のレビュー用ガイド。
  サブエージェントにもCodexにも、他の段階の結果を渡さない。
- `docs/architecture.md`「AIとの開発体制」: 担当表と、レビューを分ける理由（PR #45の実測）。
- `docs/code-review/documentation.md` §1: 入口を増やしたら、`AGENTS.md`の表・`code-reviewer.md`手順2・
  `final-check.md`手順2・`README.md`の文書一覧の4か所へ接続すると定める。
- `docs/code-review/audit.md` §4: 秘匿する監査の候補は、修正がmainに入るまで具体的に公開しない（公開リポジトリ）。
- 個人環境の`~/.claude/agents/`のレビュアーは、このworkflowに組み込まない（architecture.md）。

## 5. Scope and Non-goals

### 対象

- frontend・backend・securityの専任レビュアーの追加、`code-reviewer`の担当をアプリの外（文書・設定・CI・scripts）に絞る変更、
  4体に共通する規則の文書化、`pr-review-cycle`手順3の振り分け
- 誤検知の台帳（`docs/code-review/false-positives.md`）の新設と、記録・参照・整理の規則
- 上記に合わせた現行文書の更新（§6）

### 対象外

- GitHub Actionsで動くボット（PR作成時のAIレビュー、CIの失敗の自動修正、不要コードの定期監査）。秘密情報の設定が必要で、別に判断する
- Codexの最終チェックの役割・手順の変更
- 個人環境のレビュアー（`~/.claude/agents/`）
- `code-reviewer`の改名（§12）

### 決定済み（2026-12-14、人間が判断）

- Q1 レビュアーの分け方: **frontend・backend・securityの専任を置く**（案B）。費用の増加は承知の上で、観点ごとの深さを優先する。
- Q2 台帳への記録の条件: **リポジトリの規約・設計判断の読み違いが原因で、別のPRでも出そうなものだけ**を載せる。
- Q3 台帳を読む段: **サブエージェントだけ**。Codexには読ませず、台帳のふるいを通らない確認として残す。
- Q4 securityの項目: **人間が対応不要と判断したものだけ**を台帳に載せる。

### 決定済み（2026-12-15、人間が判断）

- 既知の未検証として扱う範囲: 台帳に**最初の項目が記録されるまで**、記録・出現の数え方・指針への移し替え・securityの判断の
  リンク先の確かめ方は、一度も通していない流れとして既知の未検証に置く。項目が1件もない台帳では、端の場合を机上で詰めても
  確かめられないため。実際に初めて通したPRで、この流れを見直す。ただし「securityと個人データの項目は人間が判断する」ことと、
  それを`pr-review-cycle`の止まる条件で守ることは、この区切りの外に置いて今回のPRで満たす。

## 6. References and Documents to Update

### 参照

- [`pr-review-cycle`](../../.claude/skills/pr-review-cycle/SKILL.md)、[`run-task`](../../.claude/skills/run-task/SKILL.md)
- [`docs/architecture.md`](../architecture.md)「AIとの開発体制」、[三段レビューのPlan](2026-10-01-three-stage-review.md)
- [`docs/code-review/`](../code-review/)（frontend・backend・documentation・final-check・audit）
- [`docs/privacy.md`](../privacy.md)（securityの専任レビュアーが個人データの観点で読む正本）
- [AIとの開発ループを改善するタスクのPlan](2026-10-07-ai-loop-improvement-tasks.md)（reviewerを変える変更は設計判断として対話で進める、という前例）

### 同じ変更で更新する現行文書

- `AGENTS.md`（PRの節のレビュー段の記述、文書の役割の`docs/code-review/`の行、Code Reviewの誤検知の扱い）
- `docs/architecture.md`（担当表と理由）
- `.claude/skills/pr-review-cycle/SKILL.md`（段の表・手順3・手順5のsecurityの判断の根拠・手順8・止まる条件）
- `.claude/agents/code-reviewer.md`（担当をアプリの外に絞る、共通規則へ移す）
- `docs/code-review/frontend/README.md`・`backend/README.md` §1（誤検知の扱いを台帳へ接続）
- `docs/code-review/documentation.md` §1（入口の接続先を専任レビュアーの定義に変える）
- `docs/code-review/final-check.md`（前段のサブエージェントの記述）
- `README.md`（文書一覧の`docs/code-review/`の説明）

## 7. Proposed Approach

### 7.1 レビュアーの構成と振り分け

| レビュアー | 起動する差分 | 読む入口 | 見ること |
| --- | --- | --- | --- |
| `frontend-reviewer`（新規） | `apps/web/`か`contracts/`を含む | `frontend/README.md`（同READMEが`security.md`を指す） | 仕様・責務・状態・異常系・test・契約（Web側） |
| `backend-reviewer`（新規） | `apps/api/`か`contracts/`を含む | `backend/README.md`（同READMEが`security.md`を指す） | 仕様・責務・状態遷移・API契約・test（api側） |
| `security-reviewer`（新規） | すべての差分 | 領域に応じた`security.md`、`docs/privacy.md` | 認証・認可、秘密情報、入力・出力、個人データの保存/送信/削除、外部送信、依存の追加、`.claude/`の権限・hook、PR本文の図に載せないもの |
| `code-reviewer`（担当を絞る） | 上の2つに当たらないファイル（`docs/`・ルートの文書・`.claude/`・`scripts/`・`.github/`・設定）か、`contracts/README.md`を含む | 文書は`documentation.md`、設定・CI・scriptsは両方のREADME。`.claude/`のSkill・agent・hookと`scripts/`は加えて`frontend/README.md` §3の「人が見ていない間に動く自動化」の行。当たる入口はすべて読む | 仕様・設計文書の整合、設定・CI・scriptsの正しさ |

1. 振り分けの正本は`pr-review-cycle`手順3に置く。差分のファイル一覧から起動するレビュアーを決め、並列に起動する。
   渡すものは全員に同じ（diff・目的・Plan）で、互いの結果は渡さない。図は`security-reviewer`に渡す
   （図に載せないものの確認が中心のため。diffとの食い違いもあわせて見る）。
2. `frontend-reviewer`・`backend-reviewer`も、READMEの手順どおりsecurityを最初に確認する（AGENTS.mdの「securityは必ず確認」を
   レビュアーごとに満たし、専任のレビュアーが動かなかったときも穴を開けないため）。深く見るのは`security-reviewer`とする。
3. 4体に共通する規則（受け取るもの、他段の結果を受け取らない、台帳の参照、報告の形式と末尾2項目、LGTMの条件、
   秘匿する監査の候補の扱い）は`docs/code-review/subagent-reviewers.md`に1か所だけ書き、各定義はそれを読むよう指す。
4. LGTMの条件: 起動したすべてのレビュアーにCritical・High・Mediumの指摘がない。
5. 回数: 起動したレビュアーを1回ずつ動かして1回と数える（「1段階で3回まで」の上限は変えない）。修正後は最新の差分で
   振り分けをやり直し、該当する全員を動かし直す（修正が別の観点の問題を生むことがあるため、指摘を出したレビュアーだけを再実行しない）。
6. 使えない場合の代替（定義が読み込まれていない、このPRが定義か共通規則を変えている）は、今の`code-reviewer`と同じ手順にする。

### 7.2 誤検知の台帳

1. `docs/code-review/false-positives.md`を作る。1件を次の項目で書く。
   - ID（`FP-001`から連番）
   - 指摘の要旨（レビュアーが何を問題としたか。1〜2行）
   - 対応不要の理由（根拠の文書・コードへのリンク）
   - 成り立つ前提（この判断が有効な条件。前提が変われば無効）
   - 判断（AI / 人間、日付、初出のPR）
   - 出現（出たPRの一覧。2回目以降は追記する）
2. 記録の条件（Q2）: 対応不要と判断した指摘のうち、**リポジトリの規約・設計判断の読み違いが原因で、別のPRでも
   出そうなもの**だけを載せる。差分に固有の誤読はこれまでどおりPR本文に書く。記録は`pr-review-cycle`手順8（再発防止）で行う。
3. 参照の規則（Q3）: サブエージェントは、指摘を報告する前に台帳を読む。指摘が台帳の項目と**対象・前提・影響のすべてで**一致するときは、
   指摘から外して「確認した範囲」に項目のIDを書く。少しでも違えば、指摘として報告する（手順3の人間が判断したsecurityの扱いと同じ基準）。
   Codexの最終チェックには読ませない（少数の指摘を再現する段で、前段のふるいを通らない独立した確認を残すため）。
   レビュアーに渡すのは`origin/main`の台帳だけにし、PRで足した項目はマージされるまで効かない（自動のループが、自分で足した項目で
   同じPR・同じタスクの後のPRのレビューを緩められないように）。
   台帳で外した指摘も「出現」に数える（数えないと出現が増えず、6が動かないため）。
4. securityの扱い（Q4）: securityと個人データの項目は、**人間が判断したものだけ**を台帳に載せる。AIが対応不要と判断したsecurityの指摘は台帳に載せない
   （手順3のとおり、もともとAIは対応不要にできない）。securityと個人データの項目には人間の判断の記録へのリンクを必須にし、レビュアーは
   リンク先に同じ内容の判断があるときだけ外す。指針へ移すかどうか・移す文面・項目の見直しも人間が判断する（指針へ移るとCodexも前提に使うため）。
   人間に判断を求める範囲の正本は台帳§3・§4に置き、`pr-review-cycle`の止まる条件はそこを指す。
5. 秘匿: 秘匿する監査の候補を扱うPRでは、台帳への記録を`audit.md` §4のとおり修正がmainに入った後のPRへ回す。台帳に攻撃の経路を書かない。
6. 整理: 同じ項目の出現が**3回**に達したら、その項目は指針の不足とみなし、該当するレビュー入口へ観点として書き移して
   台帳から消す（「指針へ移した項目」に、IDと移した先へのリンクだけを残す）。台帳を際限なく伸ばさず、最終的な正本を指針に置くため。
7. 各README §1の「継続的な誤検知が判明したら更新する」に、台帳と6の条件を接続する。

## 8. Why This Approach

- frontend・backend・securityに分けるのは、1つのコンテキストで全観点を拾うと観点どうしが注意を分け合うため（人間の判断、§5 Q1）。
  観点の文書がすでに領域ごとに分かれているので、各レビュアーはその入口をそのまま使え、観点を複製しない。
- 差分の領域で起動するレビュアーを決めるのは、関係のないレビュアーを動かす費用を避けるため。securityだけはどの差分でも動かす
  （`.claude/`の権限・hook、scripts、文書の図など、アプリの外にもsecurityの論点があるため）。
- `code-reviewer`を残してアプリの外の担当にするのは、文書・設定・CIのレビューを受け持つレビュアーが別に必要で、
  既存の参照（AGENTS.md・architecture.md・final-check.md等）を大きく変えずに済むため。
- 共通規則を1つの文書に置くのは、4つの定義に同じ規則を複製すると、片方だけ直して食い違うため。
- 台帳は「PRをまたぐ過去の判断」であって「同じPRの他段の結果」ではないので、他段の結果を渡さない原則と矛盾しない。
  ただし前段の判断で指摘が消えるという同じ種類の危険があるため、一致の基準を厳しくし（対象・前提・影響のすべて）、
  securityは人間の判断に限り、Codexは台帳を読まない独立した段として残す。
- 台帳を正本にせず、3回で指針へ移すのは、AGENTS.mdの「レビュー指針を改善する」を正本の置き場として保つため。

## 9. Data Flow

アプリのデータフローの変更はない。レビューの流れは次のとおり変わる。

```text
手順2 セルフレビュー
↓
手順3 差分のファイル一覧で振り分け、並列に起動（互いの結果は渡さない。全員が共通規則と台帳を読む）
  ├─ frontend-reviewer  （apps/web・contractsを含むとき）
  ├─ backend-reviewer   （apps/api・contractsを含むとき）
  ├─ code-reviewer      （アプリの外のファイルを含むとき）
  └─ security-reviewer  （常に。図もここ）
↓ 起動した全員がLGTM
手順4 Codex（台帳は読まない）
↓
手順5〜7 指摘の分類・修正（対応不要の理由はPR本文）
↓
手順8 再発防止：規約の読み違いで再発しそうな誤検知 → 台帳へ記録 / 出現3回 → 指針へ移す
```

台帳の正本は`docs/code-review/false-positives.md`。指針へ移した後の正本は該当するレビュー入口。

## 10. Files to Change

1つのPR（レビュー対象は15ファイル）。

- 新規: `.claude/agents/frontend-reviewer.md`・`backend-reviewer.md`・`security-reviewer.md`（専任のレビュアー）
- 新規: `docs/code-review/subagent-reviewers.md`（4体に共通する規則）
- 新規: `docs/code-review/false-positives.md`（誤検知の台帳。最初は項目がなく、形式と規則だけを置く）
- 新規: このPlan
- 変更: `.claude/agents/code-reviewer.md`（担当をアプリの外に絞り、共通の規則を共通文書へ移す）
- 変更: `.claude/skills/pr-review-cycle/SKILL.md`（段の表、手順3の振り分け・並列起動・LGTM・回数、手順5のsecurityの判断の根拠、手順8の台帳への記録と整理、止まる条件）
- 変更: `AGENTS.md`（PRの節：サブエージェントの段の記述、文書の役割、Code Reviewの誤検知の扱い）
- 変更: `docs/architecture.md`（担当表、分け方と台帳を読む段を限る理由）
- 変更: `docs/code-review/frontend/README.md`・`backend/README.md`（§1の誤検知の扱い）
- 変更: `docs/code-review/documentation.md`（§1の接続先）
- 変更: `docs/code-review/final-check.md`（前段のサブエージェントの記述）
- 変更: `README.md`（文書一覧の説明）

`run-task`は`pr-review-cycle`の手順2〜8を参照するだけなので変えない。

## 11. Libraries / APIs

新しいdependencyはない。Claude Codeのサブエージェント（`.claude/agents/*.md`）とAgent toolの並列起動を使う。

## 12. Alternatives Considered

| 案 | 内容 | 採らない理由 |
| --- | --- | --- |
| securityの専任だけ足す | `code-reviewer` + `security-reviewer` | 費用は小さいが、frontend・backendの深さは上がらない。人間がB（3体）を選んだ |
| 定義は1つで、観点を引数で変えて複数回起動する | ファイルが増えない | 観点ごとの読む文書・報告の基準を呼び出し側が毎回書くことになり、手順がskillに散らばる |
| `code-reviewer`を`docs-reviewer`へ改名する | 名前と担当が一致する | scripts・CI・設定のコードも見るため「docs」では狭い。参照の変更が増え、過去のPlanの記述とも食い違う |
| 台帳を作らず、指針に直接「誤検知の例」を書く | 正本が1か所 | 1回きりの誤読まで指針に入り、指針が読み違いの例で膨らむ。出現回数を数える場所もない |

## 13. Risks / Things to Watch

- **費用と時間**: 1回のレビューで最大4体が動き、往復のたびに全員を動かし直す。並列に起動して待ち時間の増加を抑える。
  Planを含むPRでは`code-reviewer`もほぼ毎回動く。導入後の数PRで、レビュアーごとの有効な指摘の数と所要時間を記録し、
  分け方を見直す材料にする（§14）。
- **振り分けの漏れ**: どの領域にも当たらないファイルが出ると、誰も見ない。`code-reviewer`を「frontend・backendに当たらない
  ファイルすべて」の受け皿にし、`security-reviewer`は常に動かす。
- **台帳が本当の問題を隠す**: 前提が変わったのに台帳の項目で指摘が消える。一致の基準を3点すべてにし、Codexには読ませず、
  securityは人間の判断に限る。指針へ移すときに前提を見直す。
- **自動のループが自分のreviewerを変える**: このPRは`pr-review-cycle`とレビュアーの定義を変えるため、変更前の定義で
  レビューが動く。手順3の代替（定義を読むread-onlyのagent）で新しい定義を使い、変えたファイルを「確認すること」に挙げる。
  前例どおり定期実行では進めず、この会話で進める。
- **公開リポジトリ**: 台帳に攻撃の経路や秘匿中の候補を書かない（§7.2の5）。

## 14. Verification

### Manual

- このPR自体を新しい手順3で回し、`code-reviewer`と`security-reviewer`の2体が振り分けられ（アプリのコードを含まないため）、
  並列に起動し、互いの結果を受け取っていないことを確かめる。
- `apps/web`・`apps/api`を含む過去のPRの差分（git履歴から選ぶ）で振り分けを机上で確かめ、frontend・backend・securityが
  起動対象になることを確かめる。
- 仮の項目を1件入れた台帳と、照らし合わせの規則（`subagent-reviewers.md`・レビュアーの定義・`pr-review-cycle`）を含まない
  「`origin/main`から変わったファイルの一覧」を一時ディレクトリに作り、`origin/main`の台帳と一覧の代わりに渡す（このPRがmainに
  入った後の状態を模す。このPRの実際の一覧は`subagent-reviewers.md`を含み、§4のとおり何も外れないため）。一致する指摘・前提が違う
  指摘をそれぞれ含む差分をレビュアーに渡し、前者は外され、後者は報告されることを確かめる。あわせて、一覧を渡さないときと、一覧に
  照らし合わせの規則を含めたときは、一致する指摘も外れないことを確かめる（どちらも一時ファイルなので、リポジトリには残らない）。
- 導入後の3PRで、レビュアーごとの🟡以上の指摘の数と、1回あたりの所要時間を記録する。

### Automated

- `pnpm lint:markdown`（強調記号・リンク）
- `pnpm check`（文書だけの変更だが、hookとCIと同じ検査を通す）

## 15. Definition of Done

- 手順3で差分に応じたレビュアーが並列に動き、起動した全員がLGTMで手順4へ進むことがskillから読み取れる
- 4体の定義と共通規則が食い違わず、規則が複製されていない
- 台帳の記録・参照・整理の条件が、skill・共通規則・各README §1で食い違わない
- `documentation.md` §1の接続先がすべて更新されている
- lint・CIが通る
- 人間が、振り分けの規則と、台帳がCodexを通らない理由を説明できる

## 16. Completion Record

- 状態: 2026-12-15 機械のレビューでLGTM（サブエージェントの段は上限を2度越え、人間の判断で追加の回を回した。最後はサブエージェントの
  再レビューを省き、Codexの最終チェック2回目のLGTMで締めた。どちらも人間の判断）。人間のレビュー待ち
- 実装差異: PR #162のサブエージェントのレビューで、§7.2の3・4に次を足した（台帳を通ってsecurityの指摘が消える経路と、
  出現が増えない問題をふさぐため）: 同じPRで足した項目では外さない、台帳で外した指摘も出現に数える、securityの項目は人間の判断の
  記録へのリンクを必須にする、securityの項目を指針へ移すときは人間が判断する。2回目のレビューで、レビュアーに渡す台帳を`origin/main`の版に固定した
  （積み重ねたサブのPRで、人間のレビューを経ていない項目が効くのを防ぐため）。項目に観点の欄を足し、securityの判断のリンク先をPlanの§5に限った。`security-reviewer`の見ることに、レビューの仕組み自体の変更を足した。
  3回目のレビューで、`code-reviewer`が`.claude/`のSkill・agent・hookと`scripts/`の変更で`frontend/README.md` §3の
  「人が見ていない間に動く自動化」の行も読むようにした（入口を分けたときに外れていたため）。あわせて、securityの判断のリンク先も
  `origin/main`に入ったものに限る（レビュアーに`origin/main`から変わったファイルの一覧を渡す）、「その他」の項目でも`security.md`へ
  移すなら人間が判断する、台帳への追加・変更を人間のレビュー用ガイドに挙げる、台帳を保存する前に`git fetch origin main`する、を足した。
  3回目でサブエージェントの段の上限に達したため、人間の判断（2026-12-15）で1回だけ追加のレビューを回した。
  追加の回で、人間が判断する対象が台帳（securityと個人データ）と`pr-review-cycle`（securityだけ）で食い違っていたため、
  `pr-review-cycle`は条件の中身を書かずに台帳§3・§4を指す形にした。代わりのagentを使う判定を、積み重ねた前のPRで変えた
  定義も拾えるよう`origin/main...HEAD`の一覧で行うようにした。人間の判断（2026-12-15）で§5に既知の未検証の区切りを置き、
  もう1回だけレビューを回した。Codexの最終チェック（1回目、LGTM）の後に、`security-reviewer`のLowに対応し、照らし合わせの規則
  （`subagent-reviewers.md`）がこのPRか前のPRで変わっているときは台帳で何も外さないようにした（PRが自分のレビューに効く規則を
  緩められないようにするため）。その後のレビューで、この条件にレビュアー自身の定義と`pr-review-cycle`を加え、§14 Manualの台帳の
  確認を、mainに入った後の状態を模した一覧を渡す形に直した。さらに、Codexのsecurityの指摘を分類する手順5と止まる条件で、根拠に
  使う人間の判断を手順3と同じくこのPRについての記録（このタスクのPlan、なければPR本文）に限り、台帳を使わないと明記した。
  `git fetch`が失敗したときは台帳と一覧を渡さないことも足した。AGENTS.mdの「Code Review」の誤検知の扱いも台帳を指す形に揃えた。
  `pr-review-cycle`手順5の分類の基準は変えず、securityの判断の根拠を手順3の記録に限る1文だけを足した（台帳と一致する指摘は
  レビュアーの段で外れるため）。
  Planのファイル名を、Q1の判断に合わせて`security-reviewer-and-false-positives`から`review-specialists-and-false-positives`へ変えた。
- 検証結果: `node scripts/check-markdown.mjs`（変更したmarkdown全件）と`node scripts/check-naming.mjs`が通った。
  変更したmarkdownの相対リンクがすべて存在するファイルを指すことを確かめた。`pnpm check`がworktreeで通り、PRのCIも通った。
  §14 Manualのうち、振り分けと並列起動はこのPRのレビューで通した（文書・`.claude/`だけの差分で`code-reviewer`と`security-reviewer`
  だけが起動し、定義を変えたPRなので代わりのagentに定義を読ませた）。`frontend-reviewer`・`backend-reviewer`の起動と、仮の台帳での
  照らし合わせは未実施（§5の既知の未検証。最初に台帳へ項目を記録するPRで確かめる）。Codexの最終チェックは2回ともLGTM。
- 関連: —
