# 受理から24時間の再試行期限の到来（TASK-003 Plan §20のcleanupの契機「期限到来」）。その処理の全部を後片付けへ回す。
# 期限は再試行できる上限で、止まった処理の検知には使わない（それは状態ごとの判定。GenerationWatchdog）。
module GenerationExpiry
  # 一部の記録を期限で回せなかった。ほかの記録は回し終えてから、Jobの失敗として残す
  class SweepIncomplete < StandardError; end

  module_function

  # 1件が例外を出し続けても、ほかの記録の期限の到来を止めない。失敗した記録は処理IDと例外のclassをログに残し、
  # 最後にJobを失敗させる（失敗を握りつぶさず、`solid_queue_failed_executions`にも残すため）。最後の例外には、最初に
  # 失敗した記録の例外のbacktraceを移す（どこで落ちたかを失敗したJobの記録から追えるようにする）
  def sweep(now: Time.current)
    due = Generation.where(retry_expires_at: ..now)
    errors = []
    due.where(state: Generation::CANCELABLE_STATES).find_each do |generation|
      isolated(generation, errors) { expire(generation, now) }
    end
    # Dotを保存済みの記録は取り消さず、全文を返さない印を付けて、残りの後片付けへ回す
    due.where(state: Generation::SUCCEEDED_CLEANUP_PENDING, transcript_withheld_at: nil)
       .find_each { |generation| isolated(generation, errors) { withhold(generation, now) } }
    raise_incomplete(errors) if errors.any?
  end

  def raise_incomplete(errors)
    error = SweepIncomplete.new("#{errors.size} generations could not be expired")
    error.set_backtrace(errors.first.backtrace)
    raise error
  end

  def isolated(generation, errors)
    yield
  rescue StandardError => e
    Rails.logger.error("generation expiry failed: generation_id=#{generation.id} error=#{e.class.name}")
    errors << e
  end

  def expire(generation, now)
    GenerationCancellation.request(user_id: generation.user_id, generation_id: generation.id, reason: "expired", now:)
  rescue GenerationGate::Denied
    nil # 先に別の遷移が勝った。次の巡回で見直す
  end

  def withhold(generation, now)
    withheld = Generation.where(id: generation.id, state: Generation::SUCCEEDED_CLEANUP_PENDING,
                                transcript_withheld_at: nil)
                         .update_all(transcript_withheld_at: now, updated_at: now) # rubocop:disable Rails/SkipsModelValidations
    GenerationCleanupJob.perform_later(generation.id) if withheld == 1
  end
  private_class_method :raise_incomplete, :isolated, :expire, :withhold
end
