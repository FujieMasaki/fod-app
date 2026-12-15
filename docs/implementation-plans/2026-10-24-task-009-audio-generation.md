# TASK-009 音声内容からのDot生成と保存のBackend実装 Implementation Plan

## 1. Status

実施中（2026-10-24）。コード（状態機械・API・Job・AWSのadapter）はproviderを差し替えたtestで閉じた。
実サービスでの確認（AWSの資源・認証・model idの受け入れ）は人間の作業が要るので、§5「人間の作業が要るもの」で止めている。

## 2. Goal

録音した音声をserverが受け取り、Amazon Transcribe（東京）で文字起こしし、Amazon BedrockのClaudeで
`sentence`と`summary`を生成して、本人のDotとして保存する。clientはpollingで結果を受け取り、
文字起こし全文を端末へ保存したら受領通知（ACK）を送る。止まった処理・失敗・退会・期限・取り消しのどれでも、
預けた音声と文字起こし結果を後片付けまで追う。

利用者から見ると、TASK-010/011（画面）が使う生成のAPI（`generation` tag）がそろう。

## 3. Background

- TASK-003で、provider（Transcribe東京・BedrockのClaude）、Solid Queueによる非同期、polling、
  処理の記録と9つの状態・22の遷移、入口の手続き、cleanupの5契機、命名規則を採用した
  （[TASK-003 Plan](2026-09-29-task-003-generation-design.md) §19・§20・§24・§27。
  architecture「生成の実行方式」）。
- TASK-004で`started_at`を録音attemptから決め、一回性を初回uploadの原子的関連付けで担保すると決めた
  （[dot-history.md §2](../dot-history.md)、TASK-004 Plan §18-3）。
- TASK-005で`generation` tagのendpointと、録音attemptを「serverが暗号化・署名したtokenを端末のmemoryにだけ置く」
  形にした（[`contracts/openapi.yaml`](../../contracts/openapi.yaml)）。処理の取り消し（`DELETE /api/v1/generations/{id}`）を
  足し、その認可はarchitectureが正本。
- TASK-008で`dots`（`generation_id`と`(user_id, generation_id)`の一意制約）を用意した。
- TASK-025で、Transcribeのopt-out、Bedrockの保持の`none`への固定（東京・大阪、SCP）を済ませた。
  model idごとの確認、IAM policyの中身、`none`のもとでのCSAMの扱いはこのタスクへ残した
  （[TASK-003 Plan](2026-09-29-task-003-generation-design.md) §26）。

## 4. Current State

- 開始時点はmain `71832f0`。Rails 8.1.3.1、PostgreSQL。
- tableは`users`・`user_identities`・`rate_limit_counters`・`dots`。`users`に退会の状態と世代番号の列は無い
  （TASK-008 Planは「TASK-013で足す」としたが、TASK-013はこのタスクに依存し、ここで排他に要る。§12）。
- Job基盤は無い（`AuthMailJob`はActive Jobの既定のadapter）。AWS SDKは入っていない。
- 契約には`generation` tagの5つのendpointが既にある。実装は無い。
- `ApiRequestGuard`はJSON以外のbodyを拒否する。multipartを受けるendpointを個別に許す一覧がある
  （architecture「決定済み」）。
- **このマシンにAWSの認証情報は無い**（TASK-003 Plan §26。2026-10-23に人間が確かめた）。開発・検証は
  IAM Identity Center経由で「アプリ用」アカウントだけを使う決定で、ログインは人間が行う。
- 対象の実装と仕様の差異: 契約の`TranscriptUnavailable`は「ACK後」と「期限後」を区別しない。ACK後に
  cleanupが終わるまでのあいだ全文を返さないには、処理の記録に「全文をもう返さない」という印が要る
  （TASK-003 Plan §27の「ACK自体を保存する必要はない」は、ACKの事実を別に残さないという意味で、記録の列で持つことと
  矛盾しない。記録はcleanupの後に消える）。

## 5. Scope and Non-goals

### 今回の対象

- 録音attemptの発行（`POST /api/v1/recording_attempts`）と、暗号化・署名したtokenの検証
- 音声の受け取り（`POST /api/v1/dots`。multipart・32MB・`audio/webm`/`audio/mp4`）と、S3への一時保存
- 処理の記録（`generations` table）、9つの状態、T1〜T22の遷移、入口の手続き（利用者の行のlock・世代・期限・lease）
- Job: 文字起こしの開始・完了待ち・生成・保存・cleanup、止まった処理の回収（watchdog）、期限の到来
- polling（`GET /api/v1/generations/{id}`）・再試行（`POST .../retry`）・ACK（`DELETE .../transcript`）・
  処理の取り消し（`DELETE /api/v1/generations/{id}`）
- 退会とDotの完全削除で使うcleanupの入口（service）。endpointはTASK-013（§12）
- 使用済みattemptの`id`と期限の記録（取り消し・完全削除・退会の後の作り直しを防ぐ）
- AWSのadapter（S3・Transcribe・Bedrock）と、testで差し替える偽物
- 文字起こしテキストとBedrockのrequest / responseをログに出さないこと
- 関連する現行文書（architecture・privacy・backend）の実装済み範囲の反映

### 今回の対象外

- 退会・ゴミ箱・完全削除のendpointと退会の状況（TASK-013）。このタスクは、そのendpointが呼ぶcleanupの入口と
  `users`の列までを用意し、serviceのtestで5契機を確かめる。
- 画面（TASK-010/011）。
- 本番環境（ECS）の構築。2026-10-21時点で担当タスクが無い（TASK-003 Plan §26）。

### 人間の作業が要るもの（止まる条件。コードを書き終えたところで止める）

| # | 内容 | 止まる理由 | 依存する完了条件 |
| --- | --- | --- | --- |
| H1 | アプリ用アカウントにS3 bucket（非公開・暗号化・versioning無効・lifecycle・replication/object lock無し）と、RailsとTranscribeのIAM権限を作る | 外部サービスの設定・課金 | 実サービス接続・`DeleteTranscriptionJob`の範囲・古いPUT・8の(a) |
| H2 | 開発マシンでIAM Identity Centerにログインし、`aws sts get-caller-identity`の結果がアプリ用か確かめる（最初の1回は人間の確認が要る） | 秘密情報・完了条件が人間の確認を求める | 外部へ送る前の呼び出し元の確認 |
| H3 | Bedrockのmodel idを選び、`none`で呼べること・期限付きの例外に頼らないこと・推論先が国内に収まることを一次資料と実際の呼び出しで確かめる。CSAMの検知による保存・レビューが`none`で止まるかを確かめ、確かめられなければ受け入れを判断する | 完了条件が「確かめられなければ人間の判断を求めて止まる」とする | model idごとの確認・CSAM・国内経路 |
| H4 | PumaとSolid Queueの同居の実測（concurrency・DB pool・CPU/memory・deploy中断時の回収時間） | ECSが無い。担当タスクの判断が要る | 必要な検証 |

### 今回確定しない事項

- 具体的なmodel idと最終的なpromptの文面（H3。promptは実データを見て詰める。TASK-003 Plan §17）。
- watchdogとpollingの間隔の実値は、下記§7の初期値で入れ、実測（H4）で見直す。

### 実装の中で決めたこと（人間の確認を求める）

設計の大枠はTASK-003・TASK-005で決まっている。その範囲で、次をこのタスクで決めた。PRの「確認すること」に挙げる。

- **回数の制限**（契約のRateLimitedが「採否と具体値はTASK-009で決める」としていた）: 採る。利用者ごとに1時間で、
  録音attemptの発行60回・送信60回・再試行30回。日々の記録として十分に多く、自動化された大量の送信だけを止める値にした。
  加えて、送信と再試行にそれぞれ**1日20回**の上限を置く（人間の判断、2026-10-27。理由は§13の費用）。1日の枠はUTCの0時
  （日本時間の9時）で切り替わる。同じattemptの受け取り直しと、失敗・重複で終わる要求も数える（費用を確実に抑える側に倒す）。
  録音attemptの発行は、送信の1日の枠を使い切っている間も、数えずに確かめて`429`にする（人間の判断、2026-11-29。
  発行してしまうと、録り終えてから送信で拒まれ、attemptが2時間で切れて録音を失うため）。確かめるのは発行の枠を
  数える前で、送れない日に発行の枠を減らさない。
- **全文の上限**: Bedrockへ送る全文は20,000字まで（30分の録音で約12,000字）、Transcribeが書き出した結果は2MBまで読む
  （人間の判断、2026-10-24）。超えたら送らずに失敗（契約ではprocessing_failed）にし、再試行は生成から始めて
  Transcribeをやり直さない。契約上は再試行できるが、同じ全文なので再試行しても成功しない（1日の再試行の枠だけを使う。
  正規の30分の録音は約12,000字で、主に長さを偽った音声に限られる。録り直しを案内するかはTASK-011の画面で決める）。2MBが30分の日本語の音声の結果に足りるかはH4で実測する。
- **古い送信の後始末**: 音声のPUTが実行権の期限とwatchdogの猶予（17分）を超えて確定に負けたとき、処理を別の実行
  （watchdogの確定・`upload_failed`の後の再送）が続けていれば何も消さずに既存の処理として返す（prefixごと消すと、再送・
  確定した音声まで消すため。人間の判断、2026-10-25）。記録が無い・取り消しや成功の後片付けに入ったときだけprefixで消す。
- **Transcribeの完了待ち**: threadを占有せず、15秒ごとに自分をもう一度enqueueする（§8）。
- **`users`の列**: 退会の受理時刻（`deletion_requested_at`）と世代番号（`generation`）をここで足した（§12）。
- **送信でS3に置けなかったとき**: `202`で`failed`（`upload_incomplete`）を返し、同じattemptで送り直させる。

## 6. References and Documents to Update

- 参照: [TASK-003 Plan](2026-09-29-task-003-generation-design.md) §17・§19・§20・§24・§26・§27、
  [TASK-004 Plan](2026-09-28-task-004-history-design.md) §18-3、[TASK-005 Plan](2026-10-01-task-005-api-contract.md)、
  [TASK-008 Plan](2026-10-05-task-008-dot-history.md)、[architecture](../architecture.md)「音声・文字起こしの経路と保持」
  「生成の実行方式」「データ所在地と費用」、[privacy.md](../privacy.md) §5、[dot-history.md](../dot-history.md) §2、
  [backend.md](../development/backend.md)、[contracts/README.md](../../contracts/README.md)、
  [code-review/backend](../code-review/backend/README.md)
- 更新: `docs/architecture.md`（実装済みへの反映・Job基盤）、`docs/privacy.md` §5-1（実装に合わせた記述と、Jobの記録の行。
  外部provider行は実サービスの確認後）、`docs/development/backend.md`（Job基盤とstorageが未実装という記述）、
  `docs/code-review/backend/security.md`・`docs/code-review/frontend/security.md`（実装状況とmultipart・Jobの引数の観点）、
  `contracts/openapi.yaml`・`contracts/README.md`（回数の制限の値、送信の説明の処理の順、Pumaの`413`、退会の受理後の`409`）、`docs/tasks/TASK-013-backend-data-deletion.md`
  （退会と完全削除の入口の申し送り）、`docs/tasks/TASK-010-frontend-recording.md`（Pumaの`413`の扱い）、`docs/tasks/TASK-015-privacy-security-verification.md`（費用と前段の制限）、
  `docs/journaling.md` §2・§3・§4・`docs/dot-history.md`・`docs/product.md`（Dotを作る入口のbackendが実装済みであること）、`docs/tasks/TASK-009-backend-audio-generation.md`

## 7. Proposed Approach

### 7-1. データ

- `users`に`deletion_requested_at`（NULLがactive）と`generation`（世代番号。退会の受理で1増やす）を足す。
- `generations`（処理の記録）を作る。主キーは録音attemptの`id`（UUID v4。serverが発行するので
  AWSアカウント内で一意）。列: `user_id`・`started_at`・`duration_seconds`・`audio_content_type`・`accepted_at`・
  `retry_expires_at`・`state`・`user_generation`・`upload_attempt`・`transcription_attempt`・`audio_key`・
  `transcript_key`・`transcription_job_name`・`lease_token`・`lease_expires_at`・`last_progress_at`・`failure_kind`・
  `cancel_reason`・`transcript_ready_at`・`transcript_withheld_at`。`state`・`failure_kind`・`cancel_reason`・
  `duration_seconds`はcheck制約で値を限る。
  `user_id`の外部キーは`on_delete: :restrict`（cleanupの情報を持つ記録を、利用者の行の削除で黙って消さない）。
- `consumed_recording_attempts`（`id`と`expires_at`だけ）。privacy.md §5-1の行のとおり。
- Solid Queueのtableは**同じDB**に置く（TASK-003 Plan §20「Solid QueueがRDSを使うため、Jobと記録の整合を同じDBで
  扱える」。記録の更新とenqueueを同じtransactionに入れられる）。

### 7-2. 名前（TASK-003 Plan §20「命名」）

- 音声: `audio/<処理ID>/<upload試行番号>`、文字起こし結果: `transcripts/<処理ID>/<文字起こし試行番号>.json`、
  job名: `<処理ID>-<文字起こし試行番号>`。job名は組み立てた後で`\A[0-9a-zA-Z._-]+\z`と200文字以下を検査し、
  満たさなければ例外にする（UUIDは36文字なので、試行番号が163桁を超えない限り満たす）。

### 7-3. 状態機械

- すべての遷移は`UPDATE generations SET ... WHERE id = ? AND state IN (遷移元)`の条件付き更新で行い、
  更新した行数で勝敗を決める（`Generation.transition`。真偽値を返す）。
- 入口の手続き（retry・再upload・cleanup・取り消し・Transcribeの終端後）は`GenerationGate`に集める:
  利用者の行を`FOR UPDATE` → 遷移元の確認 → 契機ごとの認可 → lease発行と条件付き更新 → commit →
  外部の呼び出し。
- 遷移ごとの実装:

| 遷移 | 起こすもの |
| --- | --- |
| T1 uploading→accepted / T2 →upload_failed / T3 →cancel_requested | upload service（PUTの成否・世代の再確認）、watchdog（`HeadObject`）／取り消し・退会・期限 |
| T4 upload_failed→uploading / T5 →cancel_requested | 同じattemptでの再送（期限内・旧lease失効）／取り消し・退会・期限 |
| T6 accepted→transcribing / T7 →cancel_requested | 文字起こし開始Job／取り消し・退会・期限 |
| T8 transcribing→generating / T9 →failed / T10 →cancel_requested | 完了待ちJob（`GetTranscriptionJob`の終端後に入口を通す）／同左 |
| T11 generating→succeeded_cleanup_pending / T12 →failed / T13 →cancel_requested | 生成Job（Dotのinsertと同一transaction）／同左 |
| T14 failed→transcribing / T15 →generating / T16 →cancel_requested | 再試行（全文が残っていれば生成から）／同左 |
| T17 succeeded_cleanup_pending→自分 / T18 →削除 / T22 →cancel_requested | cleanup Job（失敗時は新しいleaseで再実行）／Dotの完全削除・退会 |
| T19 cancel_requested→cleanup_pending | 後片付けのJob（取り消す前に動いていた実行の期限が切れてから。§16） |
| T20 cleanup_pending→自分 / T21 →削除 | cleanup Job（非終端のjobは終端まで待つ） |

- Transcribeの完了待ちはworkerのthreadを占有しない。完了待ちJobが`GetTranscriptionJob`を1回呼び、非終端なら
  一定時間後に自分をもう一度enqueueする（§8・§12）。
- cleanupは契機ごとの範囲を記録の状態と`transcript_withheld_at`から決める。`succeeded_cleanup_pending`では
  音声のprefixを消し、全文を返さない印（ACK・期限）が付いていれば文字起こし結果とjobも消して記録を消す。
  `cleanup_pending`では非終端のjobを待ってから全部を消す。消すときは現在有効なkeyではなくprefixを列挙して消す。
- watchdog（定期Job）: 更新の止まった`uploading`を`HeadObject`で判定、enqueueの無い`accepted`の再enqueue、
  `transcribing`の再確認、leaseの切れたcleanupの再実行、期限を過ぎた記録のcancel。
- 初期値（当初の案。実装での値は§16）: watchdogは1分ごと、`uploading`は最終進捗から5分でstale、leaseは15分、
  完了待ちの間隔は30秒、pollingの`poll_after_seconds`は5秒。実測（H4）で見直す。

### 7-4. API

- 契約どおりの5つのendpoint。認可は常に`current_user`へscopeし、IDを知っていることを権限にしない。
- `POST /api/v1/dots`: 音声を使う前に`X-Recording-Attempt`を検証し、既存の記録があれば音声を検証もS3へ保存もせずに返す
  （当初は「multipartを解釈する前に」と書いたが、Railsの前処理が解釈するので省けない。§16）。
  `ApiRequestGuard`の一覧にこのendpointだけを足す。
- pollingは先に`dots`を見る。全文は、記録が残り、`transcript_withheld_at`が無く、期限内のときだけ返す。

### 7-5. 外部

- AWS SDK（`aws-sdk-s3`・`aws-sdk-transcribeservice`・`aws-sdk-bedrockruntime`）。regionは`ap-northeast-1`に固定し、
  SDKのloggerを付けない。Bedrockは`Converse`で呼び、出力をschemaで検証する（`sentence` 200字・`summary` 2000字。
  `dots`のcheck制約と同じ）。
- 認証はSDKの既定の探索（開発はIAM Identity Center、本番はECS task role）。長期キーを読まない。
- 外部へ最初に送る前に、呼び出し元のアカウントを`sts get-caller-identity`で確かめる（当初はrake task
  `generation:verify_caller`の案だった。実装では、processで最初にclientを作る前に1回確かめる`GenerationProviders::CallerAccountGuard`と、
  人間が最初に表示して確かめるだけのrake task `generation:caller_identity`に分けた。§16）。比べる値はgitに入れないローカルの
  環境変数（`FOD_APP_ACCOUNT_ID`）から読み、リポジトリに記録しない。

## 8. Why This Approach

- TASK-003の状態機械を、遷移ごとに1か所の条件付き更新として実装すると、遷移テストを1本ずつ書ける
  （完了条件4）。読んでから更新する形では、retryとcancelが両方勝つ競合を防げない（TASK-003 Plan §20）。
- 完了待ちを「1回見て、終わっていなければ自分をもう一度enqueueする」形にすると、threadを占有しない。
  EventBridgeのような新しいAWS構成を足さずに済み、Solid Queueの中で閉じる。TASK-003 Plan §19の
  「threadを占有し続ける方式は、実測で成立しなければ分割する」の分割を、AWS構成を増やさずに先に行う形である。
- AWSのadapterを小さな境界にしておくと、状態機械のtestは偽物で決定的に書け、adapterのtestはSDKの
  `stub_responses`で書ける（新しいtest用gemが要らない）。

## 9. Data Flow

```text
Web: POST /recording_attempts → token（memoryだけ）
Web: POST /dots（X-Recording-Attempt + multipart）
  → Controller → GenerationUpload
     → [tx] users FOR UPDATE → active確認 → generations(uploading)作成 → commit
     → S3 PutObject(audio/<id>/<n>)
     → [tx] users FOR UPDATE → 世代確認 → uploading→accepted ＋ enqueue（同じDB）
  ← 202 Generation(processing)
Job: accepted→transcribing → Transcribe StartTranscriptionJob(<id>-<n>, Output transcripts/<id>/<n>.json)
Job(繰り返し): GetTranscriptionJob → 終端 → 入口（lock・active・世代・期限）→ transcribing→generating
Job: S3から全文 → Bedrock Converse → schema検証
     → [tx] users FOR UPDATE → 世代確認 → dots insert ＋ generating→succeeded_cleanup_pending
Job: cleanup（音声 → ACK/期限の後に全文とjob → 記録の削除）
Web: GET /generations/{id} → dotsを先に見る → succeeded（全文は条件つき）／processing／failed／expired
Web: DELETE /generations/{id}/transcript → transcript_withheld_at → cleanup
```

正本: Dotは`dots`、処理の途中の状態は`generations`、音声と全文はS3（一時）。

## 10. Files to Change

合計で20を超えるので分ける（[分け方](../development/pull-requests.md#分け方)）。統合ブランチは
`feat/task-009-audio-generation-integration`。数はレビュー対象（lockfile・`schema.rb`を除く）の見積もり。

| 順番 | ブランチ | 内容 | 主なファイル | 数 |
| --- | --- | --- | --- | --- |
| 1 | `feat/task-009-1-generation-model` | Plan・データと状態機械の核 | このPlan、migration 3つ（users・generations・consumed attempts）、`Generation`・`ConsumedRecordingAttempt`・`User`の変更、`GenerationNaming`、model spec、factory | 14 |
| 2 | `feat/task-009-2-job-and-aws` | Job基盤とAWSのadapter | Gemfile、Solid Queueのmigrationと設定、`config/generation.yml`（model id・prompt）、S3・Transcribe・Bedrockのadapterとspec、呼び出し元の確認 | 23 |
| 3 | `feat/task-009-3-cleanup` | 入口の手続き・取り消し・cleanup・ACK・期限・退会/完全削除の入口（T3・T5・T7・T10・T13・T16〜T22） | `GenerationGate`、取り消し・cleanup・ACK・期限のserviceとJob、定期実行の設定、偽物のprovider、遷移テストと5契機のspec | 20 |
| 4 | `feat/task-009-4-pipeline` | 受理から保存まで（T1・T2・T4・T6・T8・T9・T11・T12・T14・T15）とwatchdog | attempt token、upload・文字起こし開始/完了待ち・生成と保存・再試行・watchdogのserviceとJob、遷移テスト | 20 |
| 5 | `feat/task-009-5-api` | endpoint | routes・controller・serializer・`ApiRequestGuard`・回数の制限・Pumaの本文の上限・契約・request spec・通しのspec | 20 |
| 6 | `feat/task-009-6-docs` | 文書と完了の記録 | 呼び出し元を表示するtask、architecture・privacy・backend・review観点、journaling・dot-history・product、契約（413・退会の409の説明）、contracts/README、TASK-010・TASK-013・TASK-015への申し送り、このPlanとタスクファイル | 16（生成した型を除く） |

数は最終の値。2番目はレビューの指摘への修正（外部の失敗の包み方・S3から読む上限）で23になった。指摘への修正を
別のPRへ移すとそのPRに問題が残るので、上限の例外としてPRの概要に理由を書いた。レビューの観点の追加は関連PR（#108）に分けた。

取り消し・cleanupを受理から保存までより先に置くのは、受理の側（uploadの世代のずれ、Transcribeの終端後の確認）が
取り消しの入口を呼ぶためである。取り消しの遷移は、testでは記録を各状態で作って確かめられる。

## 11. Libraries / APIs

- **solid_queue**: TASK-003で採用済みのJob基盤。Rails 8の標準。同じDBに置く。
- **aws-sdk-s3 / aws-sdk-transcribeservice / aws-sdk-bedrockruntime**: S3の一時object、Transcribeのバッチ、
  BedrockのConverse。HTTPを自前で署名する代替は、SigV4の実装を持つことになり採らない。STSは
  呼び出し元の確認だけで使う（`aws-sdk-core`に含まれる）。
- **ActiveSupport::MessageEncryptor**: attempt tokenの暗号化と署名（契約が「暗号化・署名」と定める）。
  鍵は`secret_key_base`から用途別に導く。

## 12. Alternatives Considered

- **`users`の列をTASK-013で足す**（TASK-008 Planの記述）: TASK-013はこのタスクに依存し、ここで排他（完了条件6）を
  実装するには列が要る。ここで足し、TASK-013は退会のendpointからこの列とcleanupの入口を使う。
- **完了待ちでthreadを占有する**（TASK-003 Plan §19の当初案）: 30分の音声ではthreadを数分以上持ち、Pumaと同居する
  1タスク構成で詰まりやすい。再enqueueの形はthreadを持たず、Solid Queueの外の構成も増えない。
- **EventBridgeで完了を受ける**: AWS構成とIAMが増える。MVPの必須にしないとTASK-003が決めている。
- **Solid Queueを別DBに置く**（Rails 8の既定）: 記録の更新とenqueueが別transactionになり、record-firstの排他を
  2つのDBにまたがって考えることになる。

## 13. Risks / Things to Watch

- 同時実行: 遷移はすべて条件付き更新、記録の作成は主キーの一意制約で衝突させる。同じattemptの並行POSTは
  一方だけが記録を作り、他方は既存を返す。
- 古いPUTが後から完成する: keyを試行番号ごとに分け、cleanupはprefixを列挙して消す。lifecycleは保険。
  PUTの実際の挙動はH1の後に確かめる。
- ログ: 文字起こし・Bedrockのrequest/responseを例外のmessageにも入れない。SDKのloggerを付けない。
  `filter_parameters`に`audio`・`text`・`transcript`を足す。
- 退会: 退会の受理（TASK-013）がこのタスクの入口を通らずに`users`だけを書き換えると排他にならない。入口のserviceを
  TASK-013へ明示的に渡す。
- **Transcribeの費用**: Transcribeは音声の実際の長さで課金され、serverは申告の録音時間（最大30分）と大きさ（32MB）しか
  確かめない。低いbitrateのopusなら32MBで数時間分を送れ、1件でTranscribeの上限の4時間近くまで課金されうる（32MiBを
  1800秒で割ると約149kbpsで、bitrateでは見分けられない）。1時間の上限（送信60回）だけでは1アカウントの費用に上限が
  つかないので、1日20回の上限を足した。単価を東京の公開価格から推測すると、長さを偽った1件で約$6〜7、1アカウントの
  1日の最悪（送信20件と、Transcribeからやり直す再試行20件）で約$240〜280（未確認）。上限はアカウントごとなので、多くのアカウントを使われると抑えられない。AWS Budgetsの通知と
  H4の実測で見直す。確実に防ぐには音声のcontainerから実際の長さを読む必要があり、公開前の別タスクに申し送る（§16）。
- 回数の枠は固定なので、枠の境目をまたぐと短い時間に上限の2倍まで通り得る（`RateLimiter`）。送信・再試行では1日の上限が
  1時間の上限より先に効く（1時間の上限は短い時間の連打を止める値として残す）。
- watchdogは、最終進捗から1時間を過ぎた生成を拾い直さず失敗にする。文字起こしは時間によらずAWS側の状態を見る
  （終わったTranscribeの結果を捨てて有料でやり直させない）。Transcribeの待ち行列が長く詰まると、24時間の期限まで
  15秒ごとの照会が続く。
- Pumaの上限（34MB）を超えた本文への`413`はPumaが返し、Problemの形にならない（正しい画面からは起きにくい。TASK-010へ申し送る）。
- pollingには回数の制限が無く、成功してからACKまでは照会のたびにS3から全文（2MBまで）を読む。本人の処理だけで、費用は小さい。

## 14. Verification

### Automated

- model spec: 状態・失敗の種類の制約、条件付き更新、命名の制約（実際の値でjob名の文字種と長さ）
- 遷移テスト: T1〜T22を1本ずつ（`spec/services/generation_transitions/`）
- §24の遷移でない性質: polling時の判定、認可、冪等性、個別資源のcleanup失敗、T17とT22の競合（両方の順）、cleanupの5契機
- request spec: 契約との照合（committee）、認可、`Cache-Control: no-store`、ログに本文が出ないこと
- adapter spec: SDKの`stub_responses`でrequestの形（region・`OutputBucketName`・`OutputKey`・job名）を確かめる
- `pnpm check`相当（品質ゲート）

### Manual（H1〜H3の後）

- webm/opus・mp4/aacの実ファイルで、録音内容がDotへ反映されること
- `DeleteTranscriptionJob`で消える範囲、PUTの実行と終了の挙動、`none`のもとでの呼び出し

## 15. Definition of Done

- 自分で確かめられる完了条件をtestで満たし、H1〜H4に依存する完了条件を人間の作業として残す
- lint / testが通る
- 実装内容を人間が説明できる

## 16. Completion Record

- 状態: 実施中（2026-10-24）。コードとtestは6つのPRで終えた。実サービスでの確認（§5のH1〜H4）が残るので、タスクは
  In progressのまま。
- 実装差異:
  - PRを5つの予定から6つに分けた。文書と完了の記録を足すとAPIのPRが20を超えるため。取り消し・cleanupを受理から保存までの
    前に置いた（受理の側が取り消しの入口を呼ぶため）。
  - 2番目のPRで、定期実行の設定と呼び出し元を表示するtaskを後ろのPRへ移すコミットを足した（20ファイルに収めるため。
    履歴は書き換えていない）。
  - `POST /api/v1/dots`は、attemptを音声を使う前に検証して既存の処理を返すが、Railsのrequestのログ（Parameters）が
    actionの前にmultipartを解釈する。本文はPumaが受け取り終えているので、契約の「本文の再送信そのものは防げない」の範囲で、
    既存の処理の場合に音声を使わない・S3へ置かないことは守っている。
  - pollingは、Dotの無いまま`succeeded_cleanup_pending`に残る記録（Dotの完全削除の受理の前後）を404にした。
  - 契約の`POST /api/v1/dots`の説明を「multipartを解釈する前に」から「音声を使う前に」へ直した。解釈は省けないので、
    `ApiRequestGuard`が本文の大きさをContent-Length（33MB）で解析の前に制限し、長さの無い本文を受け付けない（レビューの指摘。
    制限しないと未ログインでも任意の大きさの本文を解析させられた）。
  - 初期値: watchdogは「最終進捗から2分、かつ実行権が切れてから2分」、完了待ちの間隔は15秒、後片付けの実行権は5分
    （§7-3の当初の案は5分・30秒）。実行権の期限切れを条件に足したので、生きている実行を二重に拾わない範囲で短くした。
  - T19は入口ではなく後片付けのJobが行う。取り消しは実行中の実行権のtokenだけを失効させ、期限は残す。後片付けはその期限が
    切れてから始める（実行中のJobが外部へ送り終える前に記録を消すと、外部に残ったものを記録から辿れなくなる。レビューの指摘）。
  - 呼び出し元の確認は、実行時のguard（processで最初にclientを作る前に1回）と表示だけのrake taskに分けた。設定（bucket・model id・
    アカウントID）が1つでも欠けていればどのclientも作らない（model idが未確定の間に音声だけを送らない）。
  - **認証メールのJobはSolid Queueに載せず、memoryのadapter（async）のままにした**。引数にメールアドレスと
    確認・再設定・解除のtokenを持ち、Solid Queueでは`solid_queue_jobs.arguments`に平文で残るため（レビューでsecurityのHighと
    指摘された）。
  - BedrockのclientはSDKの自動の再送をしない（`retry_mode: "standard"`・`max_attempts: 1`。環境変数`AWS_RETRY_MODE`・
    `AWS_MAX_ATTEMPTS`で変わらないことをspecで確かめる。読み取りのtimeoutは120秒）。同じ生成を二重に消費しないため。
  - 後片付けは、命名規則から導いた対象に記録のkey・job名を足して消し、失敗は処理IDと例外の種類だけをwarnのログに残す。
  - 回数の制限に、送信・再試行の1日20回を足した（§5・§13）。契約のRateLimitedに具体値を書いた。
  - 全文の上限（Bedrockへ送る全文は20,000字、Transcribeの結果は2MB）と、古い送信の後始末で処理が続いていれば消さないことを
    足した（§5。人間の判断）。S3から読むときは`AudioStore#read(key, max_bytes:)`で上限を必ず渡し、上限より1byte多い範囲だけを読む。
  - 送信でPUTが失敗に見えても、応答を失っただけかもしれないので実体を見る。完成していれば確定へ進め、無ければ`upload_failed`、
    見られなければ`uploading`のまま残してwatchdogに任せる（TASK-003 Plan §20「完成したobjectがまだ無い場合だけ再uploadを許す」）。
    置くkeyは実行権を持っている間だけ記録から読み、止まっていた古い要求が新しい試行のkeyへ上書きしない。
  - 実行権を取ったJob（完了待ち・生成・watchdog）は、取った後に記録を読み直してから外部を呼ぶ（取る前に読んだ値では、その間に
    始まった次の試行を古い試行の結果で失敗にしうる。レビューの指摘）。
  - watchdogは、文字起こしを時間で打ち切らない（§13）。完了待ちが外部の失敗を受け続けたときは、文字起こしを始めて1時間で失敗にする。
  - 本文の受け取りそのものは、Pumaの`http_content_length_limit`（34MB。guardの33MBより1MB大きい）で止める（guardが動くのは
    Pumaが本文を受け取り終えた後なので、guardだけでは解析しか防げない）。Puma（8.0.2。2026-11-29にmainを取り込んだ後の8.1.2でもソースで同じことを確かめた）はchunkedの本文も受け取り終えると
    デコード後の長さを`CONTENT_LENGTH`に入れて渡すので、Puma配下ではchunkedも33MBの判定を受け、guardの「長さの無い本文を
    受け付けない」分岐は保険になる。
  - multipartの解析の失敗のうち、Railsが`ActionController::BadRequest`に包まないもの（長すぎるboundaryなど、
    `Rack::BadRequest`を含む例外）も、guardが`422`にする。
  - 退会の受理後のpollingは、どのidにも`409 account_deletion_in_progress`を返す（契約の共通の約束）。契約のgetGenerationの説明は
    「完全削除と退会ではDotも残らないので`404`」としていたので、退会を`409`に直した（6番目のPR）。
  - 本文が34MBを超えるとPumaがProblemでない`413`（Content-Typeの無い`Payload Too Large`）を返すことを、契約のcreateDotの`413`の
    説明とcontracts/README.mdのcodeの表に書いた（6番目のPR）。
- 検証結果:
  - Solid Queueのworkerの起動の失敗（2026-11-28、2番目のPR）: `config/queue.yml`は、`RAILS_MAX_THREADS`が整数でないか
    3未満なら`ArgumentError`で起動を止める（threadsを最低1へ切り上げると、workerの接続数（threads + 2）が
    `max_connections`を超えるため。レビューの指摘）。`RAILS_MAX_THREADS=2 bin/rails server`で実際に起動すると、Puma
    （8.0.2。2026-11-29にmainを取り込んだ後の8.1.2でも同じ）は待ち受けを始めた後、forkしたsupervisorが`queue.yml`の読み込みで`ArgumentError`を出して終わり、
    solid_queueのpuma plugin（1.7.0）がそれを検知して（2秒ごとの監視）「Detected Solid Queue has gone away, stopping
    Puma...」を出し、Pumaごと止まった（起動から約6秒、終了コードは0）。待ち受けを始めてから止まるまでの数秒はrequestを
    受け付ける。未設定（既定の5）では、Pumaとsupervisor・dispatcher・worker（`pool_size: 3`）が起動し続け、`/up`が200を返した。
  - `cd apps/api && bundle exec rspec`: 690 examples, 0 failures（6番目のPRの`273f7d9`、2026-10-27。5番目の`24b7d6c`を取り込んだ版）。
    `main`（`8aa5bea`）と2番目の`58210b1`を取り込んだ後（2026-11-29、Puma 8.1.2・Rails 8.1.4.1）は698 examples, 0 failures。
    さらに5番目の`dcf774f`（録音attemptの発行で送信の1日の枠を確かめる・一時ファイルを消す）を取り込んだ後は701 examples, 0 failures。
    `bundle exec bundler-audit check`はNo vulnerabilities found。
  - `bundle exec rubocop`: no offenses。`bundle exec brakeman -q`: No warnings。`bundle exec bundler-audit check`:
    crassの指摘（GHSA-pq4g-8rxf-4g29）を1.0.8へ上げて解消した（mainも同じ版へ上げた。2026-10-27に取り込んだ）。
    6番目のPRの時点で`bundle exec bundler-audit check`はNo vulnerabilities found。
  - 遷移テスト: `spec/services/generation_transitions/`にT1〜T22（T1・T2・T3・T4は`spec/services/generation_upload_spec.rb`、
    T3は`cancellation_spec.rb`にも）。§24の遷移でない性質は`spec/requests/api/v1/generations_spec.rb`（polling・認可）、
    `generation_upload_spec.rb`（冪等性・並行送信）、`cleanup_triggers_spec.rb`（5契機）、`cleanup_spec.rb`（個別の失敗と
    T17/T22の競合の両方の順）。
  - 未実施（人間の作業が要る。§5）: 実サービスでの録音内容の反映、webm/mp4の実ファイル、`DeleteTranscriptionJob`の範囲、
    PUTの実際の挙動、model idごとの確認（推論の宛先・保持・人によるレビュー・cache）、`none`のもとでのCSAM、
    Transcribeのendpointの記録、呼び出し元の初回確認、Pumaとの同居の実測。
- 申し送り:
  - **音声の実際の長さの確認**（§13の費用）: Transcribeへ送る前に、webm/mp4のcontainerから実際の長さを読み、申告を大きく
    超える音声を拒否する。MediaRecorderのwebmにはDurationが入らないことが多く、clusterの走査が要る。公開の前に確かめることを
    [TASK-015](../tasks/TASK-015-privacy-security-verification.md)の完了条件に足した（実装は別のタスクを起こす）。
  - **TASK-010**: Pumaの上限を超えた本文への`413`はProblemの形でないので、`413`はstatusだけで`audio_too_large`として扱う。
  - **TASK-013**: 退会・完全削除の入口（上記）と、退会した利用者の処理IDを引数に持つ失敗したJobの扱い（完了条件に足した）。
  - **未ログインのmultipart**: 回数や同時の数でALB・WAFの側で制限するかを、TASK-015の完了条件（上の長さの確認と同じ項目）に足した。
  - **実装の作法**: レビューで補足した作法（ERBでの型、`Integer(value, 10)`、実行権を取った後の読み直し）を
    `docs/development/backend.md`へ移すことは、別のタスクで扱う（関連PR #108は観点だけを足した）。
- 関連: メインのPR #101、レビューの観点の追加は関連PR #108。
- 追加（2026-12-15）: PR #104のレビューを受け、定期実行を作業ごとのJobに分けた（PR #104）。記録の無い外部資源の照合と、
  後片付けの滞留の検知を7つ目のサブPRで足した（[TASK-009 orphan sweep Plan](2026-12-15-task-009-orphan-sweep.md)）。

## 17. 未決定事項（止まった理由）

コードを書き終え、§5のH1〜H4に当たったので止める。どれも人間の作業か判断が要り、推測で進めない。

| # | 判断・作業 | 選択肢 | 確認済みの事実 |
| --- | --- | --- | --- |
| H1 | S3 bucketとIAMを誰がどう作るか | A: 人間がconsoleで作り、設定（非公開・暗号化・versioning無効・lifecycle・prefixごとの権限）をこのPlanへ記録する ／ B: IaC（Terraform等）をリポジトリに足す（新しいtoolの判断が要る） | アプリ用アカウントに資源は無い。コードはbucket名を`FOD_GENERATION_BUCKET`から読む。IAMには`s3:ListBucket`（prefixを限る）が要る（無いと無いobjectが404でなく403になり、prefixの削除もできない）。作った後に、存在しない・非終端のjobを`DeleteTranscriptionJob`で消したときの実際の例外と、SDKのtimeoutの値を確かめる |
| H2 | 開発マシンの認証と呼び出し元の初回確認 | 人間がIAM Identity Centerでログインし、`bin/rails generation:caller_identity`の結果がアプリ用か確かめ、`FOD_APP_ACCOUNT_ID`をgitに入れない設定へ置く | このマシンに既定の認証情報は無い（2026-10-23）。値が無い間、S3・Transcribe・Bedrockのclientを作らない（呼び出し元の確認でもSTSを呼ぶ前に止まる） |
| H3 | Bedrockのmodel idと受け入れ | 国内に収まる経路（Geo: JPのinference profile等）から、`none`で呼べ、期限付きの例外に頼らないmodelを選び、モデルカードで推論の宛先を確かめる。CSAMの検知による保存・レビューが`none`で止まるかを確かめ、確かめられなければ受け入れを判断する | `config/generation.yml`の`bedrock_model_id`は空で、空の間はBedrockへ送らない |
| H4 | Pumaとの同居の実測 | ECSが無いので、TASK-015など実環境を作るタスクで測るか、ローカルで代わりに測るか | worker 1プロセス3 thread、DBの接続数は既定5 |

### 機械のレビューで止まった点（2026-10-24）

`pr-review-cycle`の止まる条件（1回のサブエージェントの段で3回レビューしてもLGTMにならない）に、2番目のPR（#103）で当たった。
各PRの状態と、残っている指摘は次のとおり。securityの指摘を対応不要と判断したものは無い（Highの指摘は直した）。

| PR | サブエージェント | Codex | 状態 |
| --- | --- | --- | --- |
| #102（1/6） | 2回目でLGTM | LGTM（`51151e2`） | LGTM。以後の後ろのPRの修正は、このPRの中身を変えていない（取り込みだけ） |
| #103（2/6） | 3回ともLGTMにならない | 未実行 | 止まった。下の3件が残る |
| #104（3/6） | 3回ともLGTMにならない | 未実行 | 3回目はMedium 1件（取り消し待ち・期限の切れた後片付け待ちの記録を、定期の拾い直しが拾うことのtestが無い。コードの不具合は見つかっていない） |
| #105（4/6） | 1回目の指摘を直した。2回目は未実行 | 未実行 | |
| #106（5/6） | 1回目の指摘を直した。2回目は未実行 | 未実行 | |
| #107（6/6） | 1回目の指摘を直した（`745af58`）。2回目は未実行 | 未実行 | |

上の表は2026-10-24時点の記録。その後の結果（2026-10-27）:

| PR | LGTMのコミット | 経緯 |
| --- | --- | --- |
| #102（1/6） | `51151e2` | 上のとおり |
| #103（2/6） | `bbc0924` | 下の人間の判断の後、サブエージェントの2つの段階とCodex 2回でLGTM |
| #104（3/6） | `0258a04` | `0314d9c`でLGTM。`0258a04`は#103を取り込んだだけ |
| #105（4/6） | `ef4a6e3` | サブエージェントの6つの段階、Codexは上限の5回目でLGTM。途中の判断は下のQ4・Q5 |
| #106（5/6） | `24b7d6c` | サブエージェントの2つの段階、Codex 2回。1回止まった（下のQ6） |
| #108（関連） | `251bd00` | #103〜#105のレビューで続いた型を、backendのレビュー観点に足した |

統合ブランチには2026-10-27に`main`（`6ecce8c`）を取り込み、各PRへ`git merge`で送った（コンフリクトは無い）。
2026-11-29に、依存の監査（bundler-audit）がRails・Puma・rack等の新しいadvisoryで失敗したため、`main`（`8aa5bea`）を
もう一度取り込んだ（人間の判断）。コンフリクトは2番目のPRの`Gemfile.lock`（このタスクで足したgemを残し、版は`main`に揃えた）
と6番目のPRのこのPlanの検証結果だけ。Pumaは8.0.2から8.1.2、Railsは8.1.3.1から8.1.4.1へ上がった。

人間の判断（2026-10-25〜27）:

- Q4（2026-10-25。#105のサブエージェントの段階が3回でLGTMにならなかった）: 古い送信の後始末で、処理が続いていれば
  prefixごと消さない（§5）。A（直して新しい段階を回す）を採った。
- Q5（2026-10-27。#105のCodexが2回続けて20分で打ち切られた）: A。打ち切りの前に出た指摘を直してレビューを回し直し、
  その指摘をCodexの1回目として数えた。
- Q6（2026-10-27。#106で、回数の上限ではTranscribeの費用に上限がつかないというsecurityのMedium）: 回答が無く、推奨の
  A+B（1日の上限は送信20回・再試行20回。残る前提は§13に書き、実際の長さの確認は別タスクへ）を採った。

#103の3回目に残った指摘（どれもMedium）:

1. BedrockのSDKの自動の再送を止める`retry_limit: 0`は、SDKの再送の方式が`legacy`のときだけ効く。`standard`・`adaptive`では
   `max_attempts`（既定3）が使われ、環境変数や将来のSDKの既定の変更で再送され得る。修正案: `retry_mode: "legacy"`を明示するか
   `max_attempts: 1`も渡し、specで実際の値を確かめる。
2. Solid Queueの終わったJob・失敗したJobの保持。本番は3番目のPRの定期実行で終わったJobを1時間ごとに消すが、失敗したJobの
   `solid_queue_failed_executions.error`には例外のmessageとbacktraceが残り、消す対象にならない。生成のJobは外部・DBの例外を
   包んでいるが、包んでいない例外のmessageに個人データが入る経路が無いかの確認と、保持の方針（privacy.md）が要る。
3. 認証メールのJobを`:async`に残したことで、deployや再起動で未送信のメールが消えること（以前と同じ挙動）を、判断として
   architectureに書き、代替案（Jobの引数を利用者のidだけにし、tokenをJobの中で作り直す）と比べてもらう必要がある。

判断してほしいこと:

- Q1: 上の1〜3を直して、#103のサブエージェントのレビューを続けてよいか（推奨: 続ける。1は設定の追加、2は保持の方針の記述、
  3はarchitectureの記述で、設計を変えない）。
- Q2: 認証メールのJobの扱い。A: `:async`のまま（以前と同じ。deployで未送信が消え得る） ／ B: 引数を利用者のidだけにして
  tokenをJobの中で作り直し、Solid Queueに載せる（Deviseの流れを変える）。推奨: A（このタスクの範囲を広げず、以前と同じ挙動を保つ）。

人間の判断（2026-10-24）: Q1は続ける。Q2は回答が無く、推奨のA（`:async`のまま）を採った。#103の3件は次のとおり直した。

1. Bedrockのclientを`retry_mode: "standard"`・`max_attempts: 1`にした。環境変数`AWS_RETRY_MODE`・`AWS_MAX_ATTEMPTS`を
   変えても同じ値になることをspecで確かめる（`a865ca7`）。
2. `ApplicationJob`が失敗した例外をclassの名前だけの`ApplicationJob::Failed`に包み直し、ログとSolid Queueにmessageを
   残さない（`7642dc8`）。保持の方針はprivacy.md「Jobの記録」（失敗したJobは人間が消すまで残る）。
3. architecture「実装（TASK-009）」に、`:async`で送る前のメールがdeployで失われることと、採らなかった代替案を書いた。

#103はその後のサブエージェントのレビューで、包まれないSDKの例外（`2dc7bb0`・`4fd0065`）と、YAMLで
アカウントIDが整数になる問題（`7719cea`）を直した。3回目に要確認のMedium（生成の出力の上限）が残ったので止まり、
人間が判断した（2026-10-24）。

- Q1（出力の上限）: A。`bedrock_max_tokens`を4096にし、H3で最長の出力のtoken数を測って見直す（`9c44bdc`）。
- Q2（任意の指摘）: A。今回は直さず、理由と扱う先を#103の本文に書いた（`AuthMailDeliveryJob`の失敗のmessage、
  mailerを足したときの既定の配送のJob、長期キーの強制、`expected_bucket_owner`と`s3:ListBucket`（H1）、
  `solid_queue`の版の指定、認証メールのJobのspec）。
