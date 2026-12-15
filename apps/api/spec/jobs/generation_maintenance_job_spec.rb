require "rails_helper"

RSpec.describe GenerationMaintenanceJob do
  include ActiveJob::TestHelper

  it "期限の到来した処理を後片付けへ回す" do
    expired = create(:generation, state: "failed", accepted_at: 25.hours.ago)

    described_class.perform_now("expiry")

    expect(expired.reload).to have_attributes(state: "cancel_requested", cancel_reason: "expired")
  end

  it "再実行が要る後片付けだけを拾い直す" do
    lapsed = create(:generation, state: "cleanup_pending", lease_token: SecureRandom.uuid,
                                 lease_expires_at: 1.second.ago)
    running = create(:generation, state: "cleanup_pending", lease_token: SecureRandom.uuid,
                                  lease_expires_at: 1.minute.from_now)
    waiting_for_ack = create(:generation, :transcribed, state: "succeeded_cleanup_pending")
    acknowledged = create(:generation, :transcribed, state: "succeeded_cleanup_pending",
                                                     transcript_withheld_at: Time.current)

    described_class.perform_now("cleanup_sweep")

    enqueued = enqueued_jobs.select { it["job_class"] == "GenerationCleanupJob" }.map { it["arguments"].first }
    expect(enqueued).to contain_exactly(lapsed.id, acknowledged.id)
    expect(enqueued).not_to include(running.id, waiting_for_ack.id)
  end

  it "取り消しを受理した処理は、取り消す前の実行の期限が切れてから後片付けへ渡す" do
    unowned = create(:generation, state: "cancel_requested", cancel_reason: "canceled", lease_expires_at: nil)
    lapsed = create(:generation, state: "cancel_requested", cancel_reason: "canceled", lease_expires_at: 1.second.ago)
    running = create(:generation, state: "cancel_requested", cancel_reason: "canceled",
                                  lease_expires_at: 1.minute.from_now)

    described_class.perform_now("cleanup_sweep")

    enqueued = enqueued_jobs.select { it["job_class"] == "GenerationCleanupJob" }.map { it["arguments"].first }
    expect(enqueued).to contain_exactly(unowned.id, lapsed.id)
    expect(enqueued).not_to include(running.id)
  end

  it "期限の過ぎた使用済みattemptを消す" do
    ConsumedRecordingAttempt.create!(id: SecureRandom.uuid, expires_at: 1.second.ago)
    live = ConsumedRecordingAttempt.create!(id: SecureRandom.uuid, expires_at: 1.hour.from_now)

    described_class.perform_now("consumed_attempts")

    expect(ConsumedRecordingAttempt.pluck(:id)).to eq([live.id])
  end

  describe "障害の影響範囲" do
    it "期限の到来が1件で例外を出しても、その後の記録も期限で回し、最後にJobを失敗させる" do
      # 主キーの順に回るので、失敗する記録を必ず先にする
      broken = create(:generation, id: "00000000-0000-4000-8000-000000000000", state: "failed",
                                   accepted_at: 25.hours.ago)
      healthy = create(:generation, id: "ffffffff-ffff-4fff-bfff-ffffffffffff", state: "failed",
                                    accepted_at: 25.hours.ago)
      allow(GenerationCancellation).to receive(:request).and_call_original
      allow(GenerationCancellation).to receive(:request).with(hash_including(generation_id: broken.id))
                                                        .and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(Rails.logger).to receive(:error)

      expect { described_class.perform_now("expiry") }
        .to raise_error(ApplicationJob::Failed, /GenerationExpiry::SweepIncomplete/)
      expect(healthy.reload).to have_attributes(state: "cancel_requested", cancel_reason: "expired")
      expect(Rails.logger).to have_received(:error)
        .with("generation expiry failed: generation_id=#{broken.id} error=ActiveRecord::StatementInvalid")
    end

    it "取り消しで1件が失敗しても全文を返さない印は付け、印の後にJobを積めなかった記録も失敗に数え、拾い直しが拾う" do
      broken = create(:generation, state: "failed", accepted_at: 25.hours.ago)
      saved = create(:generation, :transcribed, state: "succeeded_cleanup_pending", accepted_at: 25.hours.ago)
      unmarkable = create(:generation, :transcribed, state: "succeeded_cleanup_pending", accepted_at: 25.hours.ago)
      allow(GenerationCancellation).to receive(:request).and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(GenerationCleanupJob).to receive(:perform_later).and_call_original
      allow(GenerationCleanupJob).to receive(:perform_later).with(unmarkable.id).and_raise(ActiveRecord::StatementInvalid)
      allow(Rails.logger).to receive(:error)

      # 最初に失敗した記録の場所を残す
      expect { described_class.perform_now("expiry") }.to raise_error(ApplicationJob::Failed) do |error|
        expect([error.message, error.backtrace.first]).to match([/GenerationExpiry::SweepIncomplete/,
                                                                 satisfy { it.exclude?("generation_expiry.rb") }])
      end
      # 印の後にJobを積めなかった記録も、印は付いているので、実行権の持ち主がいない印付きの記録として拾い直しが拾う
      expect([saved, unmarkable].map { it.reload.transcript_withheld_at.present? }).to eq([true, true])
      expect(GenerationCleanupSweep.due(Time.current).pluck(:id)).to include(unmarkable.id)
      [broken, unmarkable].each { expect(Rails.logger).to have_received(:error).with(/generation_id=#{it.id} /) }
    end

    it "期限の到来が失敗し続けても、後片付けの拾い直しと使用済みattemptの掃除は別のJobとして動く" do
      allow(GenerationExpiry).to receive(:sweep).and_raise(ActiveRecord::StatementInvalid, "boom")
      lapsed = create(:generation, state: "cleanup_pending", lease_token: SecureRandom.uuid,
                                   lease_expires_at: 1.second.ago)
      ConsumedRecordingAttempt.create!(id: SecureRandom.uuid, expires_at: 1.second.ago)

      expect { described_class.perform_now("expiry") }.to raise_error(ApplicationJob::Failed)
      described_class.perform_now("cleanup_sweep")
      described_class.perform_now("consumed_attempts")

      enqueued = enqueued_jobs.select { it["job_class"] == "GenerationCleanupJob" }.map { it["arguments"].first }
      expect(enqueued).to eq([lapsed.id])
      expect(ConsumedRecordingAttempt.count).to eq(0)
    end
  end

  it "作業ごとに別の定期実行として登録されている" do
    recurring = YAML.load(Rails.root.join("config/recurring.yml").read, aliases: true)
    tasks = recurring["production"].values.select { it["class"] == described_class.name }.pluck("args")

    expect(tasks).to contain_exactly(["expiry"], ["cleanup_sweep"], ["consumed_attempts"], ["orphan_sweep"],
                                     ["overdue_check"])
    expect(tasks.flatten).to match_array(described_class::TASKS.keys)
  end

  it "記録の無い外部資源の照合と、後片付けの滞留の検知は10分ごとに動く" do
    recurring = YAML.load(Rails.root.join("config/recurring.yml").read, aliases: true)["production"]

    expect(recurring.values_at("generation_orphan_sweep", "generation_cleanup_overdue_check").pluck("schedule"))
      .to eq(["every 10 minutes", "every 10 minutes"])
  end
end
