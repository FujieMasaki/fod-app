# 生成で使う外部（S3・Transcribe・Bedrock）の入口（TASK-009 Plan §7-5）。testでは`use`で偽物へ差し替える。
#
# - 認証はSDKの既定の探索に任せる（開発はIAM Identity Center、本番はECS task role）。長期キーを読まない。探索は
#   呼び出し元の確認（STS）で1回だけ行い、その認証情報を各clientに渡す。
# - SDKのloggerを付けない。requestとresponseに音声・文字起こし・生成の入出力が入るため（architecture「ログへ出さない」）。
# - 最初に外部へ送る前に、呼び出し元がアプリ用アカウントかを確かめ、確かめた認証情報だけで送る（下のCallerAccountGuard）。
# - 設定（bucket・model id・アカウントID）が1つでも欠けていれば、どのclientも作らない。model idが未確定の間に
#   音声だけをS3やTranscribeへ送らないため。
module GenerationProviders
  # 外部の呼び出しで起き得る例外（サービスの失敗・通信の失敗・認証情報が無い／期限切れ・設定の誤り・checksumの不一致・
  # 再送の枠の枯渇）。`ServiceError`の子でないSDKの例外も挙げる（漏れると呼ぶ側の`rescue Error`を素通りするため）
  AWS_ERRORS = [Aws::Errors::ServiceError, Seahorse::Client::NetworkingError, Aws::Errors::MissingCredentialsError,
                Aws::Sigv4::Errors::MissingCredentialsError, Aws::Errors::InvalidSSOToken,
                Aws::Errors::InvalidSSOCredentials, Aws::Errors::NoSuchProfileError, Aws::Errors::MissingRegionError,
                Aws::Errors::ChecksumError, Aws::Errors::RetryCapacityNotAvailableError,
                # 呼び出しの途中で認証情報を取り直すとき（ECSのtask role）の失敗
                Aws::Errors::MetadataParserError, Aws::ECSCredentials::TokenFileReadError,
                Aws::ECSCredentials::InvalidTokenError,
                # 2xxの応答のbodyが壊れていたときの解析の失敗（JSONはBedrock・Transcribe、XMLはS3・STS）
                Aws::Json::ParseError, Aws::Xml::Parser::ParsingError].freeze
  # 送り先は東京の既定のendpointに限る。環境変数（`AWS_ENDPOINT_URL`・`AWS_ENDPOINT_URL_<SERVICE>`）や`~/.aws`の
  # `endpoint_url`による上書きを読まない（残っていると、音声・文字起こしをAWS以外へ送り、STSの確認も偽の応答で通り得るため）
  CLIENT_OPTIONS = { logger: nil, http_wire_trace: false, ignore_configured_endpoint_urls: true }.freeze
  # Bedrockの呼び出しはSDKに自動で再送させない（同じ生成を二重に消費しないため。失敗は再試行の手順で扱う）。
  # 再送の方式を`standard`に固定し、試行を1回にする（`retry_limit`は`legacy`のときだけ効き、方式と回数は環境変数
  # `AWS_RETRY_MODE`・`AWS_MAX_ATTEMPTS`でも変わるため、両方をここで決める）。
  # 長い出力を待てるよう、読み取りのtimeoutを既定の60秒より長くする。値は実測で見直す
  BEDROCK_CLIENT_OPTIONS = { retry_mode: "standard", max_attempts: 1, http_read_timeout: 120 }.freeze

  # 外部の失敗。messageには例外の種類とAWSのerror code（入力を含まない）だけを入れ、外部のmessage（入力を含み得る）を
  # 写さない。元の例外も`cause`に残さない（error trackingがcauseごと送ると、messageが外へ出るため）。
  class Error < StandardError
    def self.wrap(error)
      code = error.respond_to?(:code) ? " (#{error.code})" : ""
      new("#{error.class.name}#{code} from the provider")
    end

    def self.raise_from(error)
      raise wrap(error), cause: nil
    end
  end

  # 外部へ送る準備ができていない（設定の不足・呼び出し元のアカウントが違う）。何も送っていない
  class NotReady < Error; end

  # 外部から読むものが上限より大きい。読まなかった（待っても小さくならない）
  class TooLarge < Error; end

  # 音声・テキストをAWSへ送る前に、呼び出し元がアプリ用のメンバーアカウントであることを確かめる
  # （TASK-009の完了条件。管理アカウントや組織の外のアカウントにはopt-outやSCPが効かないため）。
  # 比べる値（`FOD_APP_ACCOUNT_ID`）はgitに入れない環境の設定から読み、リポジトリに記録しない。
  # 確かめた認証情報を返し、S3・Transcribe・Bedrockのclientにも同じものを渡す（clientごとに認証情報を探させると、
  # 確認の後に`~/.aws`の設定が変わったときに、確かめていない別のアカウントで送り得るため）。
  module CallerAccountGuard
    class Mismatch < StandardError; end

    @credentials = nil

    class << self
      def verify!(sts: nil)
        return @credentials if @credentials

        expected = GenerationSettings.app_account_id
        sts ||= Aws::STS::Client.new(region: GenerationSettings.region, **CLIENT_OPTIONS)
        actual = sts.get_caller_identity.account
        raise Mismatch, "AWS caller is not the app account; nothing was sent" unless actual == expected

        @credentials = sts.config.credentials
      end

      def reset = (@credentials = nil)
    end
  end

  class << self
    def storage = (@storage ||= AudioStore.new(client: aws_client(Aws::S3::Client), bucket: GenerationSettings.bucket))
    def transcriber = (@transcriber ||= TranscriptionGateway.new(client: aws_client(Aws::TranscribeService::Client)))

    def composer
      @composer ||= DotComposer.new(client: aws_client(Aws::BedrockRuntime::Client, **BEDROCK_CLIENT_OPTIONS))
    end

    def use(storage: nil, transcriber: nil, composer: nil)
      @storage = storage
      @transcriber = transcriber
      @composer = composer
    end

    def reset = use

    private

    def aws_client(klass, **)
      GenerationSettings.verify_ready!
      credentials = CallerAccountGuard.verify!
      klass.new(region: GenerationSettings.region, credentials:, **CLIENT_OPTIONS, **)
    # STSの呼び出しが通信の失敗・throttling等で失敗したときは、待てば直り得る外部の失敗として扱う（準備ができていない
    # 失敗にすると、呼ぶ側が待たずに処理を失敗にするため）
    rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError => e
      Error.raise_from(e)
    # clientを作り終えるまではSTS以外へ何も送っていないので、それ以外（設定の不足・アカウントの違い・認証情報の探索の
    # 失敗。profileの誤り等は種類が多く、`AWS_ERRORS`で挙げきれない）は、すべて準備ができていない失敗として扱う
    rescue StandardError => e
      raise NotReady.wrap(e), cause: nil
    end
  end
end
