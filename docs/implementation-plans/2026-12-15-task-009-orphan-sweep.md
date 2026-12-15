# TASK-009 記録の無い外部資源の回収と、後片付けの滞留の検知 Implementation Plan

## 1. Status

実施中（2026-12-15）。PR #104のレビューで出た3つの指摘への対応。定期実行の分離（指摘2）はPR #104で直した。
本Planは、残りの2つ（指摘1: 記録の無い外部資源の回収、指摘3: 後片付けの滞留の検知）をTASK-009の追加のサブPRで
入れるためのもの。退会の完了条件への反映はTASK-013のタスクファイルに書く。

## 2. Goal

- 実行権の期限が切れた後も動き続けた古い処理が、記録を消した後にS3・Transcribeへ書いたもの（記録の無い外部資源）を、
  定期の照合で最終的に回収する。
- 後片付けが外部の障害・権限の不備などで終わらないまま残っていることを、ログから人が気づける形で出す。
- 退会の完了をいつ表示してよいかを、上の照合と区別して決め、TASK-013へ渡す。

## 3. Background

- `lease_token`の条件付きUPDATEが止められるのはDBの書き込みだけで、S3とTranscribeへの書き込みは止められない。
  S3には実行権の番号で古い書き込みを弾く仕組みが無いので、「書かせない」ではなく「後から現れたものを必ず回収する」で守る。
- 記録を消した後に外部資源が現れる経路は2つある（PR #104のレビューで確認）。
  - (A) 音声のPUT（`GenerationUploadCompletion.put`）が実行権の期限（15分）より長く止まり、その間に取り消し・退会の後片付けが
    prefixと記録を消す。PUTの後の`discard`が手元のprefixを消すが、その直前にプロセスが落ちる・削除が失敗すると残る。
  - (B) Transcribeの開始（`GenerationTranscription.begin_job`）が実行権を確かめた後に15分以上止まり、その間に後片付けが
    jobを`:missing`と判断して記録まで消す。その後にjobが作られ、全文がS3へ書かれる。古い処理は自分では片付けない。
- architectureは「削除はアプリが行い、lifecycleは保険」「削除に失敗したら再実行し、残存を検知できるようにする」
  「退会は、あとから現れた残存を回収してから完了とする」と決めている。今はlifecycleしか回収できず、検知はログの警告だけで
  人へ届かない。

## 4. Current State

- 後片付け: `GenerationCleanup`（状態ごと・冪等・prefixで消す）。再実行は`GenerationCleanupSweep`が毎分拾う。
- 定期実行: `GenerationMaintenanceJob`に作業名を渡し、作業ごとに別の定期実行にしている（PR #104で分けた）。
- 外部の名前: `audio/<処理ID>/<試行番号>`、`transcripts/<処理ID>/<試行番号>.json`、Transcribeのjob名`<処理ID>-<試行番号>`
  （`GenerationNaming`）。処理IDは録音attemptのid（UUID）。
- 記録は先に作ってから外部へ書く（record-first。`GenerationUpload#create`、`GenerationTranscription#claim`）。
- 記録を消した処理IDで記録が作り直されることはない。取り消し・退会・Dotの完全削除は使用済みattemptを残し、成功した処理は
  Dotが残り、期限到来（受理から24時間）の時点でattemptの期限（録音開始から2時間）は過ぎている。
- 失敗の通知: 想定内の失敗は`warn`のログ、想定外の例外は`solid_queue_failed_executions`。人へ知らせる仕組みは無い。
- `retry_expires_at`は受理時に「受理 + 24時間」で決まり、書き換えられない（`attr_readonly`、NOT NULL、indexあり）。

## 5. Scope and Non-goals

対象:

- 記録の無い外部資源の定期の照合と回収（`GenerationOrphanSweep`）。
- 後片付けの滞留の検知（`GenerationCleanupOverdue`）。決まった形のerrorログを出すところまで。
- `GenerationUploadCompletion.discard`が音声を消せなかったときに、取り消しまで止めないこと。
- TASK-013の完了条件へ、退会の完了の条件を書くこと。

対象外:

- 後片付けの試行回数の管理とbackoff（人間の判断で入れない。2026-12-15）。
- ログから人へ通知する仕組み（CloudWatchのmetric filter・alarm・通知先）。[TASK-015](../tasks/TASK-015-privacy-security-verification.md)の
  完了条件にした（公開の前に作り、通知が届くことを確かめる）。
- 退会の完了の表示と、照合が完了した時刻を残す仕組み。TASK-013で作る（本Planは条件だけを決める）。
- 古い処理の書き込みそのものを止めること（S3・Transcribeに手段が無い。§12）。

## 6. References and Documents to Update

参照: [architecture](../architecture.md)「音声・文字起こしの経路と保持」「生成の実行方式」、[privacy.md](../privacy.md) §5、
[TASK-009 Plan](2026-10-24-task-009-audio-generation.md)、[TASK-003 Plan](2026-09-29-task-003-generation-design.md) §20、
[TASK-013](../tasks/TASK-013-backend-data-deletion.md)、[backend実装規約](../development/backend.md)。

更新する文書:

- `docs/architecture.md`「実装（TASK-009）」: 定期実行の分け方、照合、滞留の検知。
- `docs/tasks/TASK-013-backend-data-deletion.md`: 退会の完了条件。
- `docs/tasks/TASK-015-privacy-security-verification.md`: 滞留と残存を人へ知らせる仕組みと、bucketを環境ごとに分けていることの確認。
- `docs/development/backend.md`: 開発で実サービスへ送るときは、bucketを本番と分ける。
- `docs/implementation-plans/2026-10-24-task-009-audio-generation.md`: 本Planへのリンク。

## 7. Proposed Approach

### 7-1. 照合（`GenerationOrphanSweep`。10分ごと）

0. 設定がそろっていない環境（まだ外部へ何も送れない）では何もしない（`GenerationSettings.verify_ready!`。失敗したJobを
   10分ごとに積み上げないため）。
1. この環境のbucketの`audio/`と`transcripts/`の下を列挙し（`AudioStore#entries_under`）、Transcribeのjobを列挙する
   （`TranscriptionGateway#list_jobs`）。名前から処理IDを取り出し、命名規則（小文字のUUID）に合わないものは無視する。
2. `generations`に記録が無い処理IDを候補にする。
3. 処理IDごとに、資源のうち一番新しい時刻（S3の`LastModified`、jobの作成時刻）を取る。**一番新しい資源が猶予（30分）より
   新しい処理IDは、その回は扱わず、見送った数（`deferred`）に数える。** 見送った数には、この環境の資源（objectか、
   音声をこの環境のbucketから読むjob）がある処理IDだけを数える（別の環境の新しいjobで、退会の完了の判定を止めない）。
4. 候補ごとに、**消す直前に記録が無いことをもう一度確かめる**。jobは、音声をこの環境のbucketから読むもの
   （`TranscriptionGateway#media_bucket`）だけを扱う（Transcribeのjobはアカウント全体にあり、開発と本番が同じアプリ用
   アカウントを使い得るため。別の環境のDBにはそのjobの記録があるかもしれない）。扱うjobに非終端のものがあればその回は
   扱わない（終端になってから消す。非終端のjobは消せず、終わった後に全文を書くため）。
5. 音声のprefix → 全文のprefix → jobの順に消す。処理IDと消したjobの数をwarnのログに残す（記録が無いのに資源が残っていた、
   つまり古い処理の書き込みか後片付けの取りこぼしが起きた印）。
6. 処理ID 1件の失敗は捕まえて処理IDと例外のclassをerrorのログに残し、ほかの処理IDを回し終えてから`Incomplete`でJobを失敗させる。

照合と削除の間の状態の変化:

- 記録はいつも外部資源より先に作られ、記録を消した処理IDで記録が作り直されることはない（§4）。このため「記録が無い」は
  一度成り立てば変わらず、列挙・確認・削除の間に状態が変わっても、記録の無い処理IDの資源は消してよい。
- この前提が将来崩れたとき（presigned URLでの直接uploadへ移ると、記録の確定より先にobjectが置かれ得る）に備え、猶予と
  直前の確認を重ねて置く。前提は、既存のspec（使用済みattempt・Dotがある処理IDで記録を作り直さない）が守る。
- 列挙の後に古い処理が新しく書いたものは、その回の削除（prefix単位）で一緒に消えるか、次の回で消える。

途中で失敗したとき:

- 照合は状態を持たず、毎回列挙からやり直す。削除はどれも冪等（既に無ければ成功）なので、どこで落ちても次の回で続きを行える。
- 列挙そのものが失敗したら何も消さずにJobを失敗させる（`solid_queue_failed_executions`に残る）。

### 7-2. 滞留の検知（`GenerationCleanupOverdue`。10分ごと）

- `retry_expires_at`から1時間を過ぎても残っている`generations`の記録を状態ごとに数え、1件以上なら
  `generation cleanup overdue: count=<n> states=<状態>:<件数>,... oldest_retry_expires_at=<UTC>`をerrorで出す。処理IDも本文も出さない。
- 通知は、このログ行をCloudWatchのmetric filterで数え、alarmで知らせる（[TASK-015](../tasks/TASK-015-privacy-security-verification.md)の完了条件）。

すべての後片付けの経路を検知できるか（2026-12-15に確認）:

| 経路 | 記録が消えるべき時刻 | 検知 |
| --- | --- | --- |
| 成功の確定（音声だけ消す） → ACK | ACKの後の後片付け | ACKの後に滞っても、期限到来で全文を返さない印が付き、`retry_expires_at`+1時間で数える |
| 成功の確定 → ACKが無い | 期限到来（`retry_expires_at`）の後の後片付け | 同上 |
| 処理の取り消し | 取り消しの後の後片付け | 同上（取り消した記録も`retry_expires_at`を持つ） |
| 期限到来（Dotが無い） | 期限到来の後の後片付け | 同上。期限の到来そのもの（`GenerationExpiry`）が止まっても、記録が残るので数える |
| Dotの完全削除・退会 | 受理の後の後片付け | 同上 |
| 止まった処理（watchdog・失敗の確定） | 期限到来の後の後片付け | 同上 |

- 記録はどの経路でも受理から24時間（`retry_expires_at`）までに後片付けへ回り、後片付けが終われば消える。`retry_expires_at`は
  書き換えられないので、`retry_expires_at`+1時間を過ぎて残る記録は、経路によらず後片付けが滞っている。
- 限界: 早い契機（取り消し・ACK・完全削除・退会）の滞留も、気づけるのは`retry_expires_at`+1時間（受理から最大25時間）。
  退会はこれとは別に、完了の表示を§7-3の条件まで待つので、利用者に完了と見せることはない。1時間の余裕は、期限到来の直後に
  非終端のTranscribeのjobの終わりを待つ時間として置いた初期値で、実測で見直す。
- 記録の無い外部資源はこの検知では見えない。照合が消すたびにwarnのログ（§7-1の5）を出すので、同じ監視で数えられる。

### 7-3. 退会の完了（TASK-013へ渡す条件）

定期の照合（最終的な回収）と、退会の完了の表示（その時点の保証）を分ける。

- 退会の完了は、次の3つがそろった後に表示する。
  1. `GenerationWithdrawal.settled?`（本人の処理の記録が0）。
  2. 退会の受理から「最長の実行権（15分）+ 照合の猶予（30分）」を過ぎている。受理の時点で動いていた処理の実行権はすべて
     切れ、その期限内に書き終えた資源は、照合の対象になる古さになっている。
  3. 2の時刻より後に始まった照合が、例外なく終わり、非終端のjobの待ちも猶予の間の見送りも無かった。
- 完了の後に古い処理が外部資源を作り直す可能性は残る（実行権の期限を過ぎてもプロセスが止まったまま動き続けた場合。S3の
  書き込みは止められない）。作り直されるのは外部資源だけで、記録・Dotは作り直されない（条件付き更新・利用者の行のlockと
  世代番号）。その資源はDBの記録からは辿れない（中身は個人データのまま）。次の照合以降に削除を始める（通常は現れてから
  約40分後の回。非終端のjob・削除の失敗・照合の停止があれば延びる。削除が終わる時刻は約束しない）。
  lifecycleは、照合も止まっていたときの保険として残す。この残るリスクは、TASK-013で利用者への説明と合わせて扱う。
- 照合が完了した時刻を残す仕組み（3を判定するため）はTASK-013で作る。照合は結果（消した件数・非終端のjobを待った件数・
  猶予の間で見送った件数）を返し、1件でも消せなければ例外で終わる。3は「例外なく終わり、待ちと見送りが0」で判定する。
- 完了の時点の保証は「(2)より前に書かれ、(3)の照合が見た資源は消えている」まで。実行権の期限を過ぎて書かれた資源は、
  完了の前後を問わず、完了の時点で残り得る（(3)の照合の後に書かれた場合）。

### 7-4. `discard`が音声を消せなかったとき

`GenerationUploadCompletion.discard`で`delete_prefix`が外部の失敗を起こしても、warnのログを残し、実行権を持っていれば取り消しへ
進める（今は例外が抜け、取り消しまで止まる）。消せなかった音声は、記録があれば取り消しの後片付けが、無ければ照合が消す。

## 8. Why This Approach

- 書き込みを止める手段が無い以上、回収を確実にするのが一番単純で、経路を問わない。未知の経路や、プロセスが落ちた場合も拾える。
- 処理IDが外部の名前に入っているので、記録の有無だけで照合でき、利用者と外部資源を結ぶ表を新しく持たなくてよい。
- 照合を状態の無い繰り返しにすると、途中の失敗・再実行・二重起動のどれも特別な扱いが要らない。
- 滞留の検知を`retry_expires_at`の1つの条件にすると、経路ごとの時刻の列を足さずに、すべての経路を同じ条件で拾える。

## 9. Data Flow

```text
Solid Queueの定期実行（10分ごと）
  → GenerationMaintenanceJob("orphan_sweep")
     → S3 ListObjectsV2（audio/・transcripts/）＋ Transcribe ListTranscriptionJobs
     → 処理IDごとに一番新しい時刻 → 猶予より古いものだけ
     → generationsに記録が無い（DBが正本） → 直前にもう一度確認 → jobが終端
     → S3 DeleteObjects（prefix）→ Transcribe DeleteTranscriptionJob → warnのログ
  → GenerationMaintenanceJob("overdue_check")
     → generationsを状態ごとに数える（retry_expires_at + 1時間 < 今） → 1件以上ならerrorのログ
     → （公開前の監視）CloudWatchのmetric filter → alarm → 人
```

## 10. Files to Change

1つのPR（TASK-009の追加のサブPR 7。`feat/task-009-6-docs`の上に積む）。

| ファイル | 新規/変更 | 役割 |
| --- | --- | --- |
| `apps/api/app/services/generation_orphan_sweep.rb` | 新規 | 照合と回収 |
| `apps/api/app/services/generation_cleanup_overdue.rb` | 新規 | 滞留の検知 |
| `apps/api/app/services/audio_store.rb` | 変更 | 種類ごとのprefixの下の列挙（keyと更新時刻） |
| `apps/api/app/services/transcription_gateway.rb` | 変更 | jobの列挙（名前・作成時刻）と、音声を読むbucket |
| `apps/api/app/services/generation_upload_completion.rb` | 変更 | §7-4 |
| `apps/api/app/jobs/generation_maintenance_job.rb` | 変更 | 作業を2つ足す |
| `apps/api/config/recurring.yml` | 変更 | 10分ごとの定期実行 |
| `apps/api/spec/support/fake_generation_providers.rb` | 変更 | 偽物に列挙と時刻を足す |
| `apps/api/spec/services/generation_orphan_sweep_spec.rb` | 新規 | §14 |
| `apps/api/spec/services/generation_cleanup_overdue_spec.rb` | 新規 | §14 |
| `apps/api/spec/services/audio_store_spec.rb` | 変更 | 列挙 |
| `apps/api/spec/services/transcription_gateway_spec.rb` | 変更 | 列挙 |
| `apps/api/spec/services/generation_upload_spec.rb` | 変更 | §7-4 |
| `apps/api/spec/jobs/generation_maintenance_job_spec.rb` | 変更 | 登録 |
| `docs/implementation-plans/2026-12-15-task-009-orphan-sweep.md` | 新規 | 本Plan |
| `docs/implementation-plans/2026-10-24-task-009-audio-generation.md` | 変更 | 本Planへのリンク |
| `docs/architecture.md` | 変更 | 実装（TASK-009） |
| `docs/tasks/TASK-013-backend-data-deletion.md` | 変更 | 退会の完了条件 |
| `docs/tasks/TASK-015-privacy-security-verification.md` | 変更 | 監視とbucketの分離の確認 |
| `docs/development/backend.md` | 変更 | 開発のbucket |

## 11. Libraries / APIs

- S3 `ListObjectsV2`（`audio/`・`transcripts/`の下。keyと`LastModified`）。既存の`delete_prefix`も使う。
- Transcribe `ListTranscriptionJobs`（状態を指定しないと全状態を返す。1ページ100件。名前と作成時刻を使う）、
  `GetTranscriptionJob`（音声を読むbucketと状態）、`DeleteTranscriptionJob`。
- IAM: アプリのroleに`s3:ListBucket`（bucketの`audio/*`・`transcripts/*`のprefixに限る）と
  `transcribe:ListTranscriptionJobs`が要る。どちらも後片付け（prefixでの削除・jobの照会）で既に要る権限で、増えない。

## 12. Alternatives Considered

- 記録を消さずに最小限の印を一定時間残し、後でもう一度後片付けする: 印を書く前に落ちた場合と未知の経路を拾えず、印も個人データの
  扱いの対象になる。採らない。
- 古い書き込みを止める（S3の条件付き書き込み・bucket policy・IAMの一時的な権限）: S3の条件付き書き込みは「既にあれば書かない」で、
  実行権の番号による拒否ではない。書き込みのたびに権限を作り直すのは過剰。採らない。
- lifecycleに任せる: 削除時刻に上限が無く、architectureの方針に反する。保険としてだけ残す。
- 後片付けの試行回数とbackoff: 人間の判断で今回は入れない（§5）。

## 13. Risks / Things to Watch

- 列挙の費用と時間: bucketには処理中のものしか残らない前提で、MVPの規模では小さい。照合1回の時間が延びてきたら、列挙を
  分けるか間隔を見直す。
- 同じAWSアカウントの別の環境: 開発で実サービスへ送るときも、本番と同じアプリ用アカウントに入る（backend実装規約）。
  S3は照合を動かすDBごとにbucketを分けることを前提にし（architecture・backend実装規約に書き、TASK-015で確かめる）、Transcribeのjobは
  音声をこの環境のbucketから読むものだけを扱う。名前が命名規則（`<UUID>-<数字>`）に合わないjobも扱わない。
- 照合と後片付けが同じ処理IDに並ぶ: 照合は記録がある処理IDに触れないので、後片付けと競合しない。
- 前提（record-first・処理IDを作り直さない）を崩す変更: §7-1の猶予と直前の確認が守るが、その変更のPlanで照合の前提を見直す。

## 14. Verification

### Automated（異常系を中心に）

照合（`generation_orphan_sweep_spec.rb`）:

1. 記録がある処理の資源は、どの状態でも消さない。
2. 記録が無く猶予より古い処理の音声・全文・jobを消し、warnのログを残す。
3. 記録が無くても、資源のどれかが猶予より新しい処理IDは、その回は消さない。
4. 記録の無い処理のjobが非終端ならその回は何も消さず、終端になった次の回で全部消す。
5. 列挙の後・削除の前に記録が現れたら（直前の確認）、消さない。
6. 1件の削除が失敗しても、ほかの処理IDを消し、最後にJobを失敗させる。次の回で残りを消す（冪等）。
7. 列挙が失敗したら何も消さずに失敗する。
8. 命名規則に合わないkey・job名（大文字のUUIDを含む）には触れない。
8a. 設定がそろっていない環境では、列挙もせずに何もしない。
8b. 音声を別の環境のbucketから読むjobには触れない（そのjobが非終端でも、この環境の資源の削除を止めない）。
8c. 記録の無い処理IDを猶予の間で見送った数を返す。
8d. 見送った数に、別の環境の新しいjobだけの処理IDは数えない。
8e. 失敗で終わるときは、最初に失敗した処理IDの例外の場所を残す。
9. 経路(B)の再現: 実行権を確かめた後、jobを始める前に後片付けが記録を消し、その後にjobが作られて全文が書かれる → 照合が消す。

滞留の検知（`generation_cleanup_overdue_spec.rb`）:

10. `retry_expires_at`+1時間を過ぎた記録を、§7-2の表の状態（`cancel_requested`・`cleanup_pending`・`succeeded_cleanup_pending`の
    印の有無・`failed`・`uploading`）ごとに数えてerrorで出す。処理IDは出さない。
11. 過ぎていない記録だけなら何も出さない。

そのほか:

12. 経路(A)の再現: PUTの間に後片付けが記録を消し、PUTの後の自分の片付けも失敗する → 照合が消す（`generation_upload_spec.rb`）。
13. `discard`で音声を消せなくても、実行権を持つ処理を取り消しへ回す（`generation_upload_spec.rb`）。
14. 作業ごとの定期実行に、照合と検知が10分ごとで登録されている（`generation_maintenance_job_spec.rb`）。
15. 列挙のadapter（S3・Transcribe）が、種類のprefixだけを受け付け、全ページを読み、外部の失敗を包む。

### Manual（AWSの資源の構築後。TASK-015）

- 実際のbucketとTranscribeで、記録を消した処理IDのobjectとjobを置き、照合が消すことを確かめる。
- アプリのroleで`ListBucket`・`ListTranscriptionJobs`が通ることを確かめる。

## 15. Definition of Done

- §14のAutomatedが通り、rubocop・rspecが通る。
- 照合が、記録のある処理に触れず、記録の無い資源だけを、途中で失敗しても次の回で回収できる。
- 滞留の検知が、すべての後片付けの経路を`retry_expires_at`の条件で拾う。
- TASK-013の完了条件に、退会の完了の3条件と残るリスクの扱いが入っている。
- 実装内容を人間が説明できる。

## 16. Completion Record

- 状態: 実施中（2026-12-15）。コードとtestを終え、レビュー待ち。AWSでの確認（§14 Manual）はTASK-015。
- 実装差異: §14の経路(A)の再現は、upload側の割り込みを使うため`generation_upload_spec.rb`に置いた。サブエージェントの
  レビューを受け、別の環境のjobを扱わないこと（§7-1の4・§13）、設定がそろっていない環境で何もしないこと（§7-1の0）、
  見送った数を返すこと（§7-3）、監視をTASK-015の完了条件にすること（§5）を足した。
- 検証結果: `bundle exec rspec`（727 examples, 0 failures）、`bundle exec rubocop`（no offenses）。§14 Automatedの1〜15を含む。
  §14 ManualはAWSの資源が未構築のため未実施。
- 関連: PR #104（指摘の元、定期実行の分離）、[TASK-013](../tasks/TASK-013-backend-data-deletion.md)
