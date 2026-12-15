# 後片付けの滞留の検知（TASK-009 orphan sweep Plan §7-2）。記録はどの経路（成功の確定・ACK・処理の取り消し・期限到来・
# Dotの完全削除・退会・止まった処理）でも受理から24時間（`retry_expires_at`。書き換えられない）までに後片付けへ回り、
# 後片付けが終われば消える。`retry_expires_at`から1時間を過ぎて残る記録は、経路によらず後片付けが滞っている。
#
# 決まった形のerrorログを出すところまでを行い、人への通知はこのログ行を数える監視（CloudWatchのmetric filter・alarm）で行う。
# 処理IDも本文も出さない（件数・状態・時刻だけ）。
module GenerationCleanupOverdue
  # 期限到来の直後に、非終端のTranscribeのjobの終わりを待つ時間として置いた初期値。実測で見直す
  OVERDUE_AFTER = 1.hour

  module_function

  # 状態ごとの件数を返す
  def check(now: Time.current)
    # 件数と最も古い時刻を1つのqueryで取る（数えた後に後片付けが記録を消しても、食い違わないように）
    rows = Generation.where(retry_expires_at: ...(now - OVERDUE_AFTER)).group(:state)
                     .pluck(:state, Arel.sql("COUNT(*)"), Arel.sql("MIN(retry_expires_at)"))
    report(rows) if rows.any?
    rows.to_h { |state, count, _| [state, count] }
  end

  def report(rows)
    states = rows.sort.map { |state, count, _| "#{state}:#{count}" }.join(",")
    oldest = rows.map(&:last).min.utc.iso8601
    Rails.logger.error("generation cleanup overdue: count=#{rows.sum { it[1] }} states=#{states} " \
                       "oldest_retry_expires_at=#{oldest}")
  end
  private_class_method :report
end
