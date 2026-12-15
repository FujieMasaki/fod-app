# 定期実行（config/recurring.yml）。期限の到来・再実行が要る後片付けの拾い直し・使用済みattemptの掃除を、
# 作業ごとに別のJobとして積む（1つの作業が例外を出し続けても、ほかの作業を止めず、失敗は作業ごとに
# `solid_queue_failed_executions`へ残す）。
class GenerationMaintenanceJob < ApplicationJob
  TASKS = {
    "expiry" => ->(now) { GenerationExpiry.sweep(now:) },
    "cleanup_sweep" => ->(now) { GenerationCleanupSweep.sweep(now:) },
    "consumed_attempts" => ->(now) { ConsumedRecordingAttempt.expired(now).delete_all },
    # 記録の無い外部資源の回収と、後片付けの滞留の検知（TASK-009 orphan sweep Plan）
    "orphan_sweep" => ->(now) { GenerationOrphanSweep.sweep(now:) },
    "overdue_check" => ->(now) { GenerationCleanupOverdue.check(now:) }
  }.freeze

  def perform(task)
    TASKS.fetch(task).call(Time.current)
  end
end
