require "rails_helper"

RSpec.describe TranscriptionGateway do
  let(:client) { Aws::TranscribeService::Client.new(stub_responses: true, region: "ap-northeast-1") }
  let(:gateway) { described_class.new(client:) }
  let(:params) { client.api_requests.last[:params] }

  def start
    gateway.start(job_name: "id-1", media_key: "audio/id/1", content_type: "audio/mp4",
                  output_key: "transcripts/id/1.json")
  end

  it "自前のbucketへ書き出すよう指定してjobを始める" do
    expect(start).to eq(:started)
    expect(params).to include(
      transcription_job_name: "id-1", language_code: "ja-JP", media_format: "mp4",
      media: { media_file_uri: "s3://test-generation-bucket/audio/id/1" },
      output_bucket_name: "test-generation-bucket", output_key: "transcripts/id/1.json"
    )
    expect(params).not_to have_key(:job_execution_settings)
  end

  it "東京のendpointを呼ぶ" do
    expect(client.config.region).to eq("ap-northeast-1")
    expect(GenerationSettings.region).to eq("ap-northeast-1")
  end

  it "roleを設定したときだけ、そのroleで音声を読み結果を書き出させる" do
    allow(GenerationSettings).to receive(:transcribe_data_access_role_arn).and_return("arn:aws:iam::0:role/x")

    start

    expect(params[:job_execution_settings]).to eq(allow_deferred_execution: true,
                                                  data_access_role_arn: "arn:aws:iam::0:role/x")
  end

  it "同じ名前のjobが既にあれば、新しく作らずに合流する" do
    client.stub_responses(:start_transcription_job, "ConflictException")

    expect(start).to eq(:exists)
  end

  it "jobの状態を返す。無ければ:missing" do
    statuses = %w[QUEUED IN_PROGRESS COMPLETED FAILED].map { { transcription_job: { transcription_job_status: it } } }
    client.stub_responses(:get_transcription_job, [*statuses, "NotFoundException"])

    expect(Array.new(5) { gateway.status("id-1") }).to eq(%i[in_progress in_progress completed failed missing])
  end

  it "照会がBadRequestなら一覧で確かめ、同じ名前のjobが無ければ:missing、あれば失敗にする" do
    client.stub_responses(:get_transcription_job, "BadRequestException")
    client.stub_responses(:list_transcription_jobs, [
                            { transcription_job_summaries: [{ transcription_job_name: "id-10" }] },
                            { transcription_job_summaries: [{ transcription_job_name: "id-1" }] }
                          ])

    expect(gateway.status("id-1")).to eq(:missing)
    expect { gateway.status("id-1") }.to raise_error(GenerationProviders::Error)
    expect(params).to eq(job_name_contains: "id-1")
  end

  it "すべての状態のjobを、全ページにわたって名前と作成時刻で列挙する。外部の失敗は包む" do
    created = Time.utc(2026, 12, 15)
    client.stub_responses(:list_transcription_jobs, [
                            { transcription_job_summaries: [{ transcription_job_name: "id-1", creation_time: created }],
                              next_token: "next" },
                            { transcription_job_summaries: [{ transcription_job_name: "id-2",
                                                              creation_time: created }] },
                            "BadRequestException"
                          ])

    expect(gateway.list_jobs).to eq([TranscriptionGateway::Job.new(name: "id-1", created_at: created),
                                     TranscriptionGateway::Job.new(name: "id-2", created_at: created)])
    expect(client.api_requests.first[:params]).to eq(max_results: 100)
    expect { gateway.list_jobs }.to raise_error(GenerationProviders::Error)
  end

  it "jobが音声を読むbucketを返す。jobが無ければnil、BadRequestで一覧にあれば失敗にする" do
    client.stub_responses(:get_transcription_job, [
                            { transcription_job: { media: { media_file_uri: "s3://own-bucket/audio/x/1" } } },
                            "NotFoundException", "BadRequestException", "BadRequestException"
                          ])
    client.stub_responses(:list_transcription_jobs, [
                            { transcription_job_summaries: [] },
                            { transcription_job_summaries: [{ transcription_job_name: "id-1" }] }
                          ])

    expect(Array.new(3) { gateway.media_bucket("id-1") }).to eq(["own-bucket", nil, nil])
    expect { gateway.media_bucket("id-1") }.to raise_error(GenerationProviders::Error)
  end

  it "jobを消す。既に無ければ成功" do
    client.stub_responses(:delete_transcription_job, [{}, "NotFoundException"])

    expect { gateway.delete("id-1") }.not_to raise_error
    expect { gateway.delete("id-1") }.not_to raise_error
  end

  it "BadRequestは状態を見直し、存在しなければ成功、非終端ならNotTerminal、終端なら失敗にする" do
    client.stub_responses(:delete_transcription_job, "BadRequestException")
    client.stub_responses(:get_transcription_job, [
                            "NotFoundException", "BadRequestException",
                            { transcription_job: { transcription_job_status: "IN_PROGRESS" } },
                            { transcription_job: { transcription_job_status: "COMPLETED" } }
                          ])
    client.stub_responses(:list_transcription_jobs, transcription_job_summaries: [])

    expect { gateway.delete("id-1") }.not_to raise_error
    expect { gateway.delete("id-1") }.not_to raise_error
    expect { gateway.delete("id-1") }.to raise_error(TranscriptionGateway::NotTerminal)
    expect { gateway.delete("id-1") }.to raise_error(GenerationProviders::Error)
  end

  it "BadRequestの後の一覧が失敗しても外部の例外を包み、BadRequestをcauseに残さない" do
    client.stub_responses(:get_transcription_job, "BadRequestException")
    listed = { transcription_job_summaries: [{ transcription_job_name: "id-1" }] }
    client.stub_responses(:list_transcription_jobs, ["LimitExceededException", listed])

    expect { gateway.status("id-1") }.to raise_error(GenerationProviders::Error) { expect(it.cause).to be_nil }
    expect { gateway.status("id-1") }.to raise_error(GenerationProviders::Error) { expect(it.cause).to be_nil }
  end

  it "削除がBadRequestで非終端と分かったときも、BadRequestをcauseに残さない" do
    client.stub_responses(:delete_transcription_job, "BadRequestException")
    client.stub_responses(:get_transcription_job, transcription_job: { transcription_job_status: "IN_PROGRESS" })

    expect { gateway.delete("id-1") }.to raise_error(TranscriptionGateway::NotTerminal) { expect(it.cause).to be_nil }
  end

  it "書き出された結果から全文を取り出す。形が違えばnil" do
    json = { results: { transcripts: [{ transcript: "今日は散歩した" }] } }.to_json

    expect(described_class.text_from(json)).to eq("今日は散歩した")
    expect(described_class.text_from("{}")).to be_nil
    expect(described_class.text_from("not json")).to be_nil
    expect(described_class.text_from("[1]")).to be_nil
    expect(described_class.text_from('{"results":"x"}')).to be_nil
  end
end
