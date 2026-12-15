# S3へ音声を置くことと、置いたあとの確定・置けなかったときの記録（TASK-003 Plan §20「退会と進行中処理の排他」の3）。
# uploadのrequestと、放置された`uploading`を拾うwatchdogの両方が使う。
module GenerationUploadCompletion
  module_function

  # 実行権を持つ試行のkeyへ置く。keyは実行権と同じ行から、実行権を持っている間だけ読む（止まっていた古い要求が、
  # watchdogの`upload_failed`と再送の後に、新しい試行のkeyへ古い音声を上書きしないため）。実行権を失っていれば
  # 置かずに確定へ進み、確定に負けた結果で答える。置けなければfalse（確定へ進まない）
  def put(generation_id, lease_token, audio)
    key = Generation.where(id: generation_id, state: Generation::UPLOADING, lease_token:).pick(:audio_key)
    GenerationProviders.storage.put(key, audio.io, content_type: audio.content_type) if key
    true
  rescue GenerationProviders::Error
    settle_failed_put(generation_id, lease_token, key)
  end

  # PUTが失敗に見えても、応答を失っただけでobjectは完成していることがある。再送を許すのは完成したobjectがまだ無い
  # 場合だけ（TASK-003 Plan §20「冪等性」）なので、実体を見て、完成していれば確定へ進め、無ければ`upload_failed`
  # （T2）にする。実体を見られなければ`uploading`のまま残し、実行権の期限の後にwatchdogが同じ確認をする
  def settle_failed_put(generation_id, lease_token, key)
    return true if GenerationProviders.storage.exists?(key)

    fail(generation_id, lease_token)
    false
  rescue GenerationProviders::Error
    false
  end

  # T1: 利用者の行をlockして世代番号を確かめ、`accepted`にしてJobをenqueueする。
  # ずれていれば（退会・取り消しを受理した後に置かれた）、置いた音声を消して取り消しへ回す（T3）。
  # 結果は :accepted / :canceled / :superseded（実行権を失い、処理は別の実行が続けている）
  def complete(generation_id, lease_token)
    accepted = ActiveRecord::Base.transaction do
      generation = Generation.find_by(id: generation_id)
      user = generation && User.lock.find(generation.user_id)
      next false unless user && same_generation?(user, generation) && accept(generation_id, lease_token)

      GenerationTranscribeJob.perform_later(generation_id)
      true
    end
    accepted ? :accepted : discard(generation_id, lease_token)
  end

  def same_generation?(user, generation) = !user.deletion_requested? && user.generation == generation.user_generation

  def accept(generation_id, lease_token)
    Generation.transition(generation_id, from: Generation::UPLOADING, to: Generation::ACCEPTED,
                                         holding: lease_token, lease_token: nil, lease_expires_at: nil)
  end

  # T2: 音声が届ききらなかった。同じattemptの期限内なら送り直せる
  def fail(generation_id, lease_token)
    Generation.transition(generation_id, from: Generation::UPLOADING, to: Generation::UPLOAD_FAILED,
                                         holding: lease_token, failure_kind: "upload_incomplete",
                                         lease_token: nil, lease_expires_at: nil)
  end

  # 確定できなかったときの後始末。実行権を失っただけで処理が続いているなら（watchdogが`upload_failed`にした後の
  # 再送や、watchdogによる確定）何も消さない。prefixごと消すと、再送・確定した音声まで消すため。置いた音声は、
  # その処理の成功・期限切れの後片付けがprefixを列挙して消す。
  # それ以外（記録が消えた・取り消しや成功の後片付けに入った・実行権を持ったまま世代がずれた）は手元のprefixで
  # 消す（後片付けが先に終わっていると、objectだけが残る）。実行権を持っていれば取り消しへ回す
  def discard(generation_id, lease_token)
    generation = Generation.find_by(id: generation_id)
    holding = generation && holding?(generation, lease_token)
    return :superseded if generation && !holding && !winding_down?(generation)

    delete_own_audio(generation_id)
    GenerationCancellation.request(user_id: generation.user_id, generation_id:, reason: "withdrawn") if holding
    :canceled
  rescue GenerationGate::Denied
    :canceled
  end

  # 消せなくても取り消しまでは進める。消し残した音声は、記録があれば取り消しの後片付けが、無ければ記録の無い外部資源の
  # 照合（GenerationOrphanSweep）が消す
  def delete_own_audio(generation_id)
    GenerationProviders.storage.delete_prefix(GenerationNaming.audio_prefix(generation_id))
  rescue GenerationProviders::Error => e
    Rails.logger.warn("generation upload discard deferred: generation_id=#{generation_id} error=#{e.class.name}")
  end

  def holding?(generation, token) = generation.state == Generation::UPLOADING && generation.lease_token == token
  def winding_down?(generation) = generation.canceled? || generation.state == Generation::SUCCEEDED_CLEANUP_PENDING
  private_class_method :settle_failed_put, :same_generation?, :accept, :discard, :delete_own_audio, :holding?,
                       :winding_down?
end
