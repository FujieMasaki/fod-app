require "rails_helper"

RSpec.describe GenerationProviders do
  let(:verified_credentials) { Aws::Credentials.new("akid", "secret") }

  after { described_class.reset }

  it "呼び出し元のアカウントを確かめてから、東京・loggerなしのclientを作る" do
    allow(described_class::CallerAccountGuard).to receive(:verify!).and_return(verified_credentials)
    allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
    described_class.reset

    client = described_class.storage.instance_variable_get(:@client)

    expect(described_class::CallerAccountGuard).to have_received(:verify!)
    expect(client.config).to have_attributes(region: "ap-northeast-1", logger: nil, http_wire_trace: false)
  end

  it "S3・Transcribe・Bedrockのclientは、呼び出し元を確かめた認証情報で送る（clientごとに探索させない）" do
    allow(described_class::CallerAccountGuard).to receive(:verify!).and_return(verified_credentials)
    allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
    described_class.reset

    clients = [described_class.storage, described_class.transcriber, described_class.composer]
              .map { it.instance_variable_get(:@client) }

    expect(clients.map { it.config.credentials }).to all(be(verified_credentials))
  end

  it "BedrockのclientはSDKに自動で再送させない（同じ生成を二重に消費しない）。環境変数で再送の方式や回数を変えても同じ" do
    allow(described_class::CallerAccountGuard).to receive(:verify!).and_return(verified_credentials)
    allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("AWS_RETRY_MODE").and_return("adaptive")
    allow(ENV).to receive(:[]).with("AWS_MAX_ATTEMPTS").and_return("5")
    described_class.reset

    expect(described_class.composer.instance_variable_get(:@client).config).to have_attributes(retry_mode: "standard",
                                                                                               max_attempts: 1)
  end

  it "呼び出し元を確かめられなければclientを作らない（外部へ送らない）" do
    allow(described_class::CallerAccountGuard).to receive(:verify!).and_raise(described_class::CallerAccountGuard::Mismatch)
    allow(Aws::S3::Client).to receive(:new)
    described_class.reset

    expect { described_class.storage }.to raise_error(GenerationProviders::NotReady)
    expect(Aws::S3::Client).not_to have_received(:new)
  end

  it "認証情報が無ければ、外部へ送る準備ができていない失敗として返す" do
    allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
    allow(described_class::CallerAccountGuard).to receive(:verify!).and_raise(Aws::Errors::MissingCredentialsError)
    described_class.reset

    expect { described_class.transcriber }.to raise_error(GenerationProviders::NotReady) { expect(it.cause).to be_nil }
  end

  it "呼び出し元の確認でSTSが一時的に失敗したときは、準備ができていない失敗ではなく外部の失敗として返す" do
    allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
    sts = Aws::STS::Client.new(stub_responses: true, region: "ap-northeast-1")
    sts.stub_responses(:get_caller_identity, ["Throttling", Seahorse::Client::NetworkingError.new(StandardError.new)])
    allow(Aws::STS::Client).to receive(:new).and_return(sts)
    described_class.reset

    2.times do
      expect { described_class.storage }.to raise_error(GenerationProviders::Error) do |error|
        expect(error).not_to be_a(GenerationProviders::NotReady)
        expect(error.cause).to be_nil
      end
    end
  end

  it "ServiceErrorの子でないSDKの例外（IAM Identity Centerのsessionの期限切れ等）も、外部の失敗として包む" do
    store = AudioStore.new(client: Aws::S3::Client.new(stub_responses: true, region: "ap-northeast-1"), bucket: "b")
    allow(store.instance_variable_get(:@client)).to receive(:put_object).and_raise(Aws::Errors::InvalidSSOToken)

    expect { store.put("audio/x/1", "bytes", content_type: "audio/webm") }
      .to raise_error(GenerationProviders::Error) { expect(it.cause).to be_nil }
  end

  [
    Aws::Json::ParseError.new(JSON::ParserError.new("body")),
    Aws::Xml::Parser::ParsingError.new("body", 1, 1)
  ].each do |error|
    it "応答の解析の失敗（#{error.class.name}）も、messageを写さずに外部の失敗として包む" do
      store = AudioStore.new(client: Aws::S3::Client.new(stub_responses: true, region: "ap-northeast-1"), bucket: "b")
      allow(store.instance_variable_get(:@client)).to receive(:put_object).and_raise(error)

      expect { store.put("audio/x/1", "bytes", content_type: "audio/webm") }
        .to raise_error(GenerationProviders::Error) { expect([it.message, it.cause]).to eq(["#{error.class.name} from the provider", nil]) }
    end
  end

  context "when 環境変数でendpointを上書きしている" do
    around do |example|
      names = %w[AWS_ENDPOINT_URL AWS_ENDPOINT_URL_S3 AWS_ENDPOINT_URL_STS]
      original = names.index_with { ENV.fetch(it, nil) }
      names.each { ENV[it] = "https://elsewhere.example" }
      example.run
    ensure
      original.each { |name, value| ENV[name] = value }
      described_class::CallerAccountGuard.reset
    end

    before do
      allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
      allow(Aws::STS::Client).to receive(:new).and_wrap_original do |original_new, **options|
        original_new.call(**options).tap do |sts|
          sts.stub_responses(:get_caller_identity, account: "111111111111", arn: "arn", user_id: "u")
        end
      end
      described_class::CallerAccountGuard.reset
      described_class.reset
    end

    it "上書きを読まず、STSを含むどのclientも東京の既定のendpointへ送る" do
      s3 = described_class.storage.instance_variable_get(:@client)

      expect(Aws::STS::Client).to have_received(:new).with(hash_including(ignore_configured_endpoint_urls: true))
      expect(s3.config.endpoint.to_s).to eq("https://s3.ap-northeast-1.amazonaws.com")
    end
  end

  it "clientを作る途中の失敗（認証情報の探索の誤り等）は、準備ができていない失敗として返す" do
    allow(described_class::CallerAccountGuard).to receive(:verify!).and_return(verified_credentials)
    allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
    allow(Aws::S3::Client).to receive(:new).and_raise(Aws::Errors::NoSourceProfileError)
    described_class.reset

    expect { described_class.storage }.to raise_error(GenerationProviders::NotReady) { expect(it.cause).to be_nil }
  end

  it "model idが未設定の間は、S3・Transcribeのclientも作らない（音声だけを外部へ送らない）" do
    allow(described_class::CallerAccountGuard).to receive(:verify!).and_return(verified_credentials)
    allow(GenerationSettings).to receive(:bedrock_model_id).and_raise(GenerationSettings::NotConfigured)
    allow(Aws::S3::Client).to receive(:new)
    described_class.reset

    expect { described_class.storage }.to raise_error(GenerationProviders::NotReady)
    expect(described_class::CallerAccountGuard).not_to have_received(:verify!)
    expect(Aws::S3::Client).not_to have_received(:new)
  end

  describe GenerationProviders::CallerAccountGuard do
    let(:sts) { Aws::STS::Client.new(stub_responses: true, region: "ap-northeast-1") }

    before { described_class.reset }
    after { described_class.reset }

    def caller_account(account) = sts.stub_responses(:get_caller_identity, account:, arn: "arn", user_id: "u")

    it "呼び出し元が設定のアプリ用アカウントなら通し、以後は確かめ直さない" do
      allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
      caller_account("111111111111")

      2.times { described_class.verify!(sts:) }

      expect(sts.api_requests.size).to eq(1)
    end

    it "確かめたSTSのclientの認証情報を返す（同じ認証情報で外部へ送るため）" do
      allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
      caller_account("111111111111")

      expect(described_class.verify!(sts:)).to be(sts.config.credentials)
    end

    it "環境変数のアカウントID（数字だけ）を文字列として読み、STSの値と一致させる" do
      original = ENV.fetch("FOD_APP_ACCOUNT_ID", nil)
      ENV["FOD_APP_ACCOUNT_ID"] = "012345670123"
      config = Rails.application.config_for(:generation, env: "development")
      allow(GenerationSettings).to receive(:config).and_return(config)
      caller_account("012345670123")

      expect { described_class.verify!(sts:) }.not_to raise_error
    ensure
      ENV["FOD_APP_ACCOUNT_ID"] = original
    end

    it "違うアカウントなら止める" do
      allow(GenerationSettings).to receive(:app_account_id).and_return("111111111111")
      caller_account("222222222222")

      expect { described_class.verify!(sts:) }.to raise_error(described_class::Mismatch)
    end

    it "比べる値が設定されていなければ、呼び出し元を確かめる前に止める" do
      expect { described_class.verify!(sts:) }.to raise_error(GenerationSettings::NotConfigured)
      expect(sts.api_requests).to be_empty
    end
  end
end
