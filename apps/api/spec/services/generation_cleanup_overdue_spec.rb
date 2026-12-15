require "rails_helper"

# 後片付けの滞留の検知（TASK-009 orphan sweep Plan §7-2・§14）。
RSpec.describe GenerationCleanupOverdue do
  let(:user) { create(:user) }
  let(:overdue_accepted_at) { (Generation::RETRY_WINDOW + described_class::OVERDUE_AFTER + 1.minute).ago }
  # 経路ごとに、後片付けが滞ったまま残った記録
  let!(:stuck) do
    [
      { state: "cancel_requested", cancel_reason: "canceled" }, # 処理の取り消し
      { state: "cleanup_pending", cancel_reason: "withdrawn" }, # 退会・Dotの完全削除
      { state: "succeeded_cleanup_pending" }, # 成功の確定の後、ACKも期限の印も無い
      { state: "succeeded_cleanup_pending", transcript_withheld_at: Time.current }, # ACK・期限の後
      { state: "failed", failure_kind: "generation_failed" }, # 期限の到来そのものが止まった
      { state: "uploading" } # 止まった処理
    ].map { create(:generation, :transcribed, user:, accepted_at: overdue_accepted_at, **it) }
  end

  before { allow(Rails.logger).to receive(:error) }

  it "retry_expires_atから1時間を過ぎた記録を、経路によらず状態ごとに数え、処理IDを出さずにerrorで出す" do
    create(:generation, user:, state: "cleanup_pending", cancel_reason: "expired",
                        accepted_at: (Generation::RETRY_WINDOW + 30.minutes).ago) # 1時間の余裕の内

    expect(described_class.check).to eq("cancel_requested" => 1, "cleanup_pending" => 1,
                                        "succeeded_cleanup_pending" => 2, "failed" => 1, "uploading" => 1)
    expect(Rails.logger).to have_received(:error).with(
      "generation cleanup overdue: count=6 states=cancel_requested:1,cleanup_pending:1,failed:1," \
      "succeeded_cleanup_pending:2,uploading:1 oldest_retry_expires_at=#{(overdue_accepted_at + 24.hours).utc.iso8601}"
    )
    stuck.each { |record| expect(Rails.logger).not_to have_received(:error).with(/#{record.id}/) }
  end

  it "1時間の余裕の内の記録だけなら何も出さない" do
    Generation.where(id: stuck.map(&:id)).delete_all
    create(:generation, user:, state: "cleanup_pending", cancel_reason: "expired",
                        accepted_at: (Generation::RETRY_WINDOW + 59.minutes).ago)

    expect(described_class.check).to eq({})
    expect(Rails.logger).not_to have_received(:error)
  end
end
