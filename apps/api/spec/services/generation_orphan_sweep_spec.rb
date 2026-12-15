require "rails_helper"

# 記録の無い外部資源の照合と回収（TASK-009 orphan sweep Plan §7-1・§14）。
RSpec.describe GenerationOrphanSweep do
  include ActiveJob::TestHelper

  include_context "with fake generation providers"

  let(:user) { create(:user) }
  let(:later) { (described_class::GRACE + 1.second).from_now }

  # 記録を消した後に残った処理の資源（音声・全文・終端のjob）
  def orphan(job_status: :completed)
    id = SecureRandom.uuid
    storage.objects["audio/#{id}/1"] = { body: "audio", modified_at: Time.current }
    storage.objects["transcripts/#{id}/1.json"] = { body: "{}", modified_at: Time.current }
    transcriber.jobs["#{id}-1"] = { status: job_status, created_at: Time.current }
    id
  end

  def remains(id) = [storage.keys.grep(/#{id}/), transcriber.jobs.keys.grep(/#{id}/)]

  before do
    allow(Rails.logger).to receive_messages(warn: nil, error: nil, info: nil)
    # testの設定はアカウントIDを空にしている。偽物のproviderで、設定のそろった環境として動かす
    allow(GenerationSettings).to receive(:verify_ready!)
  end

  it "記録がある処理の資源は、どの状態でも消さない" do
    owned = Generation::STATES.map do |state|
      create(:generation, :transcribed, user:, state:).tap { seed_resources(it) }
    end

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 0, waiting: 0, deferred: 0)
    owned.each { expect(remains(it.id).map(&:size)).to eq([2, 1]) }
  end

  it "記録が無く猶予より古い処理の音声・全文・jobを消し、消したことをwarnのログに残す" do
    id = orphan

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 1, waiting: 0, deferred: 0)
    expect(remains(id)).to eq([[], []])
    expect(Rails.logger).to have_received(:warn).with("generation orphan reclaimed: generation_id=#{id} jobs=1")
  end

  it "記録が無くても、資源のどれかが猶予より新しい処理IDは、その回は消さない" do
    id = orphan
    storage.objects["audio/#{id}/2"] = { body: "audio", modified_at: later - 1.minute }

    described_class.sweep(now: later)

    expect(remains(id).map(&:size)).to eq([3, 1])
  end

  it "記録の無い処理のjobが非終端なら何も消さず、終端になった次の回で全部消す" do
    id = orphan(job_status: :in_progress)

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 0, waiting: 1)
    expect(remains(id).map(&:size)).to eq([2, 1])

    transcriber.jobs["#{id}-1"][:status] = :completed
    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 1)
    expect(remains(id)).to eq([[], []])
  end

  it "列挙の後・削除の前に記録が現れたら（消す直前の確認）、消さない" do
    id = orphan
    # 記録の無い処理IDを絞り込んだ後、消す直前の確認の前に記録が現れる
    allow(Generation).to receive(:exists?).and_wrap_original do |original, **conditions|
      create(:generation, :transcribed, id:, user:, state: "failed") unless Generation.where(id:).any?
      original.call(**conditions)
    end

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 0)
    expect(remains(id).map(&:size)).to eq([2, 1])
  end

  it "1件の削除が失敗しても、ほかの処理IDを消してからJobを失敗させ、次の回で残りを消す（冪等）" do
    ids = [orphan, orphan]
    storage.fail_next(:delete_prefix)

    expect { described_class.sweep(now: later) }.to raise_error(described_class::Incomplete)
    expect(ids.map { remains(it).flatten.empty? }).to contain_exactly(true, false)
    expect(Rails.logger).to have_received(:error).with(/\Ageneration orphan sweep failed: .* error=GenerationProviders::Error\z/)

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 1, deferred: 0)
    expect(ids.map { remains(it) }).to all(eq([[], []]))
  end

  it "設定がそろっていない環境では、列挙もせずに何もしない（失敗したJobを積み上げない）" do
    id = orphan
    allow(GenerationSettings).to receive(:verify_ready!).and_raise(GenerationSettings::NotConfigured)
    storage.fail_next(:entries_under)

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 0, waiting: 0, deferred: 0)
    expect(remains(id).map(&:size)).to eq([2, 1])
  end

  it "音声を別の環境のbucketから読むjobには触れない（開発と本番が同じアカウントを使い得る）" do
    foreign = SecureRandom.uuid
    transcriber.jobs["#{foreign}-1"] = { status: :completed, created_at: Time.current, bucket: "another-env-bucket" }
    mixed = orphan
    transcriber.jobs["#{mixed}-2"] = { status: :in_progress, created_at: Time.current, bucket: "another-env-bucket" }

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 1, waiting: 0)
    expect(transcriber.jobs.keys).to contain_exactly("#{foreign}-1", "#{mixed}-2")
    expect(storage.keys.grep(/#{mixed}/)).to eq([])
  end

  it "記録の無い処理IDを猶予の間で見送った数を返す（退会の完了の判定に使う）" do
    orphan
    create(:generation, user:, state: "uploading").tap { seed_resources(it) }

    expect(described_class.sweep).to have_attributes(reclaimed: 0, deferred: 1)
  end

  it "見送った数に、別の環境の新しいjobだけの処理IDは数えない（退会の完了の判定を止めない）" do
    transcriber.jobs["#{SecureRandom.uuid}-1"] =
      { status: :in_progress, created_at: Time.current, bucket: "another-env-bucket" }

    expect(described_class.sweep).to have_attributes(reclaimed: 0, waiting: 0, deferred: 0)
  end

  it "失敗で終わるときは、最初に失敗した処理IDの例外の場所を残す" do
    orphan
    storage.fail_next(:delete_prefix)

    expect { described_class.sweep(now: later) }.to raise_error(described_class::Incomplete) do |error|
      expect(error.backtrace.first).to include("fake_generation_providers.rb")
    end
  end

  it "列挙が失敗したら何も消さずに失敗する" do
    id = orphan
    transcriber.fail_next(:list_jobs)

    expect { described_class.sweep(now: later) }.to raise_error(GenerationProviders::Error)
    expect(remains(id).map(&:size)).to eq([2, 1])
  end

  it "命名規則に合わないkey・job名には触れない" do
    storage.objects["audio/not-a-generation/1"] = { body: "audio", modified_at: Time.current }
    storage.objects["audio/#{SecureRandom.uuid.upcase}/1"] = { body: "audio", modified_at: Time.current }
    storage.objects["other/#{SecureRandom.uuid}/1"] = { body: "x", modified_at: Time.current }
    transcriber.jobs["someone-elses-job"] = { status: :completed, created_at: Time.current }

    described_class.sweep(now: later)

    expect(storage.keys.size).to eq(3)
    expect(transcriber.jobs.keys).to eq(["someone-elses-job"])
  end

  it "経路(B): 実行権を確かめた後・jobを始める前に後片付けが記録を消し、その後に作られたjobと全文を消す" do
    generation = create(:generation, user:, state: "accepted").tap { seed_resources(it) }
    transcriber.before_next(:start) do
      GenerationCancellation.cancel_by_user(user:, generation_id: generation.id)
      expect(GenerationCleanup.perform(generation.id, now: (GenerationGate::LEASE_DURATION + 1.second).from_now))
        .to eq(:done)
    end

    expect(GenerationTranscription.start(generation.id)).to eq(:canceled)
    transcriber.complete(GenerationNaming.job_name(generation.id, 1), "消したはずの全文")
    expect(remains(generation.id).map(&:size)).to eq([1, 1])

    expect(described_class.sweep(now: later)).to have_attributes(reclaimed: 1)
    expect(remains(generation.id)).to eq([[], []])
  end
end
