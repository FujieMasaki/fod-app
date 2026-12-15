require "rails_helper"

RSpec.describe ApplicationJob do
  let(:job_class) do
    stub_const("FailingJob", Class.new(described_class) do
      def perform(error) = raise(error)
    end)
  end

  def failure_of(error)
    job_class.perform_now(error)
  rescue described_class::Failed => e
    e
  end

  it "失敗した例外のmessage（入力を含み得る）を外へ出さず、classの名前とbacktraceだけを残す" do
    error = failure_of(ArgumentError.new("transcript: 今日は歯医者に行った"))

    expect(error.message).to eq("ArgumentError in FailingJob")
    expect(error.cause).to be_nil
    expect(error.backtrace.join).to include("application_job_spec.rb")
  end

  it "外部の失敗を包んだ例外（messageに入力を含まない）はmessageを残す" do
    message = "Aws::Errors::ServiceError (Throttling) from the provider"

    expect { job_class.perform_now(GenerationProviders::Error.new(message)) }
      .to raise_error(described_class::Failed, "GenerationProviders::Error: #{message} in FailingJob")
  end

  describe "独自例外のサブクラス" do
    it "外部の失敗のサブクラス（NotReady・TooLarge）も、外部の失敗と同じくmessageを残す" do
      expect(failure_of(GenerationProviders::NotReady.new("Aws::Errors::MissingCredentialsError from the provider"))
               .message)
        .to eq("GenerationProviders::NotReady: Aws::Errors::MissingCredentialsError from the provider in FailingJob")
      expect(failure_of(GenerationProviders::TooLarge.new("object exceeds 10 bytes; not read")).message)
        .to eq("GenerationProviders::TooLarge: object exceeds 10 bytes; not read in FailingJob")
    end

    it "外部の失敗の系統でない独自例外は、サブクラスでもmessageを消す" do
      stub_const("GenerationRejected", Class.new(StandardError))
      stub_const("TranscriptRejected", Class.new(GenerationRejected))

      expect(failure_of(TranscriptRejected.new("transcript: 今日は歯医者に行った")).message)
        .to eq("TranscriptRejected in FailingJob")
      expect(failure_of(GenerationProviders::CallerAccountGuard::Mismatch.new("account 123456789012")).message)
        .to eq("GenerationProviders::CallerAccountGuard::Mismatch in FailingJob")
    end
  end

  describe "外部サービスの失敗" do
    let(:job_class) do
      stub_const("ProviderJob", Class.new(described_class) do
        def perform(error) = GenerationProviders::Error.raise_from(error)
      end)
    end

    # 外部のmessageには、送った入力（メールアドレス・文字起こし）が写り得る
    [
      Aws::S3::Errors::AccessDenied.new(nil, "denied for taro@example.com"),
      Aws::BedrockRuntime::Errors::ValidationException.new(nil, "input: 今日は歯医者に行った"),
      Seahorse::Client::NetworkingError.new(StandardError.new("connection reset by taro@example.com"))
    ].each do |provider_error|
      it "#{provider_error.class.name}のmessage（個人情報を含み得る）を、Jobの失敗に写さない" do
        error = failure_of(provider_error)

        expect(error.message).not_to include("taro@example.com", "歯医者")
        expect(error.message).to start_with("GenerationProviders::Error: #{provider_error.class.name}")
        expect(error.message).to end_with("from the provider in ProviderJob")
        expect(error.cause).to be_nil
      end
    end
  end

  describe "正常なJob" do
    let(:job_class) do
      stub_const("SucceedingJob", Class.new(described_class) do
        cattr_accessor :performed, default: []

        def perform(value)
          performed << value
          "done: #{value}"
        end
      end)
    end

    it "失敗の包み直しが、実行と戻り値を妨げない" do
      expect(job_class.perform_now("a")).to eq("done: a")
      expect(job_class.performed).to eq(["a"])
    end

    it "queueを経由しても実行される" do
      perform_enqueued_jobs { job_class.perform_later("b") }

      expect(job_class.performed).to eq(["b"])
    end
  end
end
