namespace :generation do
  # 最初に音声・テキストをAWSへ送る前に、人間が呼び出し元のアカウントを確かめるために使う（TASK-009の完了条件）。
  # 表示した値がアプリ用なら、gitに入れない環境の設定の`FOD_APP_ACCOUNT_ID`へ置く。アカウントIDもARN（末尾が
  # ログインした人の名前になり得る）も、リポジトリ・PR本文・記事に記録しない。
  desc "AWSの呼び出し元のアカウントを表示する（音声やテキストは送らない）"
  task caller_identity: :environment do
    # 実行時の確認と同じく、endpointの上書きを読まない（表示がAWS以外の応答にならないように）
    identity = Aws::STS::Client.new(region: GenerationSettings.region, **GenerationProviders::CLIENT_OPTIONS)
                               .get_caller_identity
    puts "account: #{identity.account}"
    puts "arn: #{identity.arn}"
  end
end
