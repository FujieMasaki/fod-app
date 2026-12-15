# 音声と文字起こし結果を置くS3 bucket（非公開・暗号化・versioning無効。bucketの設定は構築時に確かめる）。
# keyは`GenerationNaming`が処理IDと試行番号から導いたものだけを扱う。
class AudioStore
  def initialize(client:, bucket:)
    @client = client
    @bucket = bucket
  end

  def put(key, body, content_type:)
    @client.put_object(bucket: @bucket, key:, body:, content_type:)
  rescue *GenerationProviders::AWS_ERRORS => e
    GenerationProviders::Error.raise_from(e)
  end

  def exists?(key)
    @client.head_object(bucket: @bucket, key:)
    true
  rescue Aws::S3::Errors::NotFound
    false
  rescue *GenerationProviders::AWS_ERRORS => e
    GenerationProviders::Error.raise_from(e)
  end

  # 無ければnil。`max_bytes`より大きければ読まずに`TooLarge`にする（外部が書いたobjectをそのままメモリへ載せないため）。
  # 大きさを確かめる呼び出しと読む呼び出しを分けると間にobjectが替わり得るので、上限より1byte多い範囲だけを1回で取る
  def read(key, max_bytes:)
    body = @client.get_object(bucket: @bucket, key:, range: "bytes=0-#{max_bytes}").body.read
    raise GenerationProviders::TooLarge, "object exceeds #{max_bytes} bytes; not read" if body.bytesize > max_bytes

    body
  rescue Aws::S3::Errors::NoSuchKey
    nil
  # 空のobjectに範囲を指定すると、S3は範囲の誤りとして答える
  rescue Aws::S3::Errors::InvalidRange
    ""
  rescue *GenerationProviders::AWS_ERRORS => e
    GenerationProviders::Error.raise_from(e)
  end

  # prefixの下をすべて消す。現在有効なkeyだけでなく、古い試行のPUTが後から完成したobjectも拾う
  # （TASK-003 Plan §20「孤児の回収」）。既に無ければ何もしない（冪等）。
  def delete_prefix(prefix)
    # 誤ってbucket全体や別の処理のprefixを消さないよう、`<種類>/<処理ID>/`の形だけを受け付ける
    raise ArgumentError, "unexpected prefix" unless prefix.match?(%r{\A[a-z]+/[0-9a-f-]{36}/\z})

    keys_under(prefix).each_slice(1000) do |keys|
      response = @client.delete_objects(bucket: @bucket, delete: { objects: keys.map { { key: it } }, quiet: true })
      raise GenerationProviders::Error, "S3 refused to delete #{response.errors.size} objects" if response.errors.any?
    end
  rescue *GenerationProviders::AWS_ERRORS => e
    GenerationProviders::Error.raise_from(e)
  end

  Entry = Data.define(:key, :modified_at)

  # 種類（`audio/`・`transcripts/`）の下のobjectをすべて、keyと更新時刻で返す（記録の無いobjectの照合に使う。
  # GenerationOrphanSweep）。bucket全体を列挙しないよう、`<種類>/`の形だけを受け付ける
  def entries_under(kind_prefix)
    raise ArgumentError, "unexpected prefix" unless kind_prefix.match?(%r{\A[a-z]+/\z})

    @client.list_objects_v2(bucket: @bucket, prefix: kind_prefix).each_page.flat_map do |page|
      page.contents.map { Entry.new(key: it.key, modified_at: it.last_modified) }
    end
  rescue *GenerationProviders::AWS_ERRORS => e
    GenerationProviders::Error.raise_from(e)
  end

  def keys_under(prefix)
    @client.list_objects_v2(bucket: @bucket, prefix:).each_page.flat_map { |page| page.contents.map(&:key) }
  end
end
