# 記録の無い外部資源の照合と回収（TASK-009 orphan sweep Plan §7-1）。実行権の期限が切れた後も動き続けた古い処理が、
# 後片付けで記録を消した後にS3・Transcribeへ書いたものや、古い処理が自分で片付ける前に落ちて残ったものを消す。
#
# - 記録はいつも外部資源より先に作られ、記録を消した処理IDで記録は作り直されない（使用済みattempt・Dot・attemptの期限）。
#   このため「記録が無い」は一度成り立てば変わらず、列挙と削除の間に状態が変わっても、記録の無い処理IDの資源は消してよい。
#   前提が将来崩れたときに備え、新しい資源がある処理IDは猶予の間は扱わず、消す直前にも記録が無いことを確かめる。
# - S3はこの環境のbucketだけを列挙する。Transcribeのjobはアカウント全体にあり、開発と本番が同じアプリ用アカウントを
#   使い得るので、音声をこの環境のbucketから読むjobだけを扱う（別の環境のDBには、そのjobの記録があるかもしれないため）。
# - 状態を持たず、毎回列挙からやり直す。削除はどれも冪等なので、途中で落ちても次の回で続きを行える。
# - 処理ID 1件の失敗はほかの処理IDを止めず、最後にJobを失敗させる（失敗を握りつぶさない）。
module GenerationOrphanSweep
  # 最長の実行権（15分）より長くとる。値は初期値
  GRACE = 30.minutes
  # 命名規則（GenerationNaming）が作るのは小文字だけ。削除のprefixの形（小文字）とそろえる
  UUID = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
  KEY_FORMAT = %r{\A(?:#{GenerationNaming::AUDIO_PREFIX}|#{GenerationNaming::TRANSCRIPT_PREFIX})/(#{UUID})/}
  JOB_FORMAT = /\A(#{UUID})-\d+\z/

  # 一部の処理IDの資源を消せなかった。ほかの処理IDは回し終えてから、Jobの失敗として残す
  class Incomplete < StandardError; end

  # 消した処理IDの数・非終端のjobを待った数・猶予の間で見送った記録の無い処理IDの数
  # （TASK-013が退会の完了の判定に使う。どれかが残る回は「残りが無い」と言えない）
  Result = Data.define(:reclaimed, :waiting, :deferred)

  module_function

  def sweep(now: Time.current)
    # 設定がそろっていない環境（まだ外部へ何も送れない）では、列挙もしない。失敗したJobを積み上げないため
    return Result.new(reclaimed: 0, waiting: 0, deferred: 0) unless configured?

    resources = listed
    settled, young = orphans(resources).partition { resources.fetch(it)[:newest] <= now - GRACE }
    outcomes, errors = reclaim_all(settled, resources)
    # 見送った数には、この環境の資源がある処理IDだけを数える（別の環境の新しいjobで、退会の完了の判定を止めない）
    tally(outcomes, errors, deferred: young.count { ours?(resources.fetch(it)) })
  end

  def reclaim_all(ids, resources)
    errors = []
    [ids.map { |id| isolated(id, errors) { reclaim(id, resources.fetch(id)) } }, errors]
  end

  def orphans(resources) = resources.keys - Generation.where(id: resources.keys).pluck(:id)

  def configured?
    GenerationSettings.verify_ready!
    true
  rescue GenerationSettings::NotConfigured
    Rails.logger.info("generation orphan sweep skipped: generation settings are not configured")
    false
  end

  # 最後の例外には、最初に失敗した処理IDの例外のbacktraceを移す（どこで落ちたかを失敗したJobの記録から追えるようにする）
  def tally(outcomes, errors, deferred:)
    if errors.any?
      error = Incomplete.new("#{errors.size} orphaned generations could not be reclaimed")
      error.set_backtrace(errors.first.backtrace)
      raise error
    end

    Result.new(reclaimed: outcomes.count(:reclaimed), waiting: outcomes.count(:waiting), deferred:)
  end

  # 処理IDごとに、jobの名前・この環境のbucketのobjectがあるか・資源のうち一番新しい時刻。命名規則に合わない名前は扱わない
  def listed
    (object_sightings + job_sightings).group_by(&:first).transform_values do |rows|
      { jobs: rows.filter_map(&:last), objects: rows.any? { it.last.nil? }, newest: rows.map { it[1] }.max }
    end
  end

  # [処理ID, 時刻, job名かnil]
  def object_sightings
    [GenerationNaming::AUDIO_PREFIX, GenerationNaming::TRANSCRIPT_PREFIX]
      .flat_map { GenerationProviders.storage.entries_under("#{it}/") }
      .filter_map { |entry| (id = entry.key[KEY_FORMAT, 1]) && [id, entry.modified_at, nil] }
  end

  def job_sightings
    GenerationProviders.transcriber.list_jobs
                       .filter_map { |job| (id = job.name[JOB_FORMAT, 1]) && [id, job.created_at, job.name] }
  end

  # 非終端のjobがあれば、終端になってから消す（非終端のjobは消せず、終わった後に全文を書くため）
  def reclaim(id, resource)
    return :skipped if Generation.exists?(id:)

    jobs = owned_jobs(resource[:jobs])
    return :skipped unless ours?(resource, jobs) # 別の環境のjobだけ
    return :waiting if jobs.any? { GenerationProviders.transcriber.status(it) == :in_progress }

    delete_all(id, jobs)
    # 記録が無いのに資源が残っていた（古い処理の書き込みか、後片付けの取りこぼし）。監視で数える
    Rails.logger.warn("generation orphan reclaimed: generation_id=#{id} jobs=#{jobs.size}")
    :reclaimed
  end

  # objectがあればTranscribeへ問い合わせない（見送りを数えるときに、余計な呼び出しとその失敗を増やさない）
  def ours?(resource, jobs = nil) = resource[:objects] || (jobs || owned_jobs(resource[:jobs])).any?

  def owned_jobs(names)
    bucket = GenerationSettings.bucket
    names.select { GenerationProviders.transcriber.media_bucket(it) == bucket }
  end

  def delete_all(id, jobs)
    GenerationProviders.storage.delete_prefix(GenerationNaming.audio_prefix(id))
    GenerationProviders.storage.delete_prefix(GenerationNaming.transcript_prefix(id))
    jobs.each { GenerationProviders.transcriber.delete(it) }
  end

  def isolated(id, errors)
    yield
  rescue StandardError => e
    Rails.logger.error("generation orphan sweep failed: generation_id=#{id} error=#{e.class.name}")
    errors << e
    :failed
  end
  private_class_method :reclaim_all, :orphans, :configured?, :tally, :listed, :object_sightings, :job_sightings,
                       :reclaim,
                       :ours?, :owned_jobs, :delete_all, :isolated
end
