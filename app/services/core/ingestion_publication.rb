require "zlib"

module Core
  class IngestionPublication
    class Forbidden < StandardError; end
    class Conflict < StandardError; end
    class Limited < StandardError; end
    class TooLarge < IngestionWorkers::Rejected; end
    Rejected = IngestionWorkers::Rejected
    Unavailable = IngestionGate::Unavailable
    FAILURE_CODES = { Rejected => "rejected", TooLarge => "rejected", Conflict => "conflict", Forbidden => "forbidden",
      Limited => "limit", Unavailable => "unavailable" }.freeze
    RATINGS = { "safe" => "s", "questionable" => "q", "explicit" => "e", "s" => "s", "q" => "q", "e" => "e" }.freeze

    def initialize(user:, token: nil, bearer_claims: nil, ip:)
      @user_id = user.id
      @token = token
      @bearer_claims = bearer_claims
      @ip = ip
    end

    def call(file:, tags:, rating:, key: nil, md5: nil)
      operation, = call_with_replay(file: file, tags: tags, rating: rating, key: key, md5: md5)
      operation
    end

    def call_with_replay(file:, tags:, rating:, key: nil, md5: nil)
      raise Unavailable unless IngestionGate.available?
      max_bytes = IngestionWorkers.max_bytes
      raise Rejected unless file.is_a?(ActionDispatch::Http::UploadedFile) && file.size >= 1
      raise TooLarge if file.size > max_bytes
      file.rewind
      bytes = +"".b
      hasher = Digest::SHA256.new
      while (chunk = file.read(64.kilobytes))
        raise TooLarge if bytes.bytesize + chunk.bytesize > max_bytes

        hasher.update(chunk)
        bytes << chunk
      end
      raise Rejected unless bytes.bytesize == file.size && bytes.present?
      raise Rejected if md5 && (!md5.is_a?(String) || md5.downcase != Digest::MD5.hexdigest(bytes))
      raise Rejected if key && (!key.is_a?(String) || !key.match?(/\A[a-zA-Z0-9._:-]{1,128}\z/))
      raise Rejected unless rating.is_a?(String) && RATINGS.key?(rating.downcase)

      sha = hasher.hexdigest
      attributes = { sha256: sha, byte_count: bytes.bytesize, file_ext: IngestionWorkers.format_of(bytes),
        tags: plain_tags(tags), rating: RATINGS.fetch(rating.downcase) }
      request_key = Digest::SHA256.hexdigest(key ? "key:#{key}" : "sha256:#{sha}")
      operation = admit!(request_key, attributes, bytes)
      return [operation, true] if operation.post_id

      # No row lock or transaction across scanner/decoder I/O. Retrying
      # after a timeout always verifies the persisted bytes from scratch.
      operation.reload
      result = IngestionWorkers.new.verify!(operation)
      [publish!(operation, result), false]
    rescue TooLarge, Rejected, Conflict, Forbidden, Limited, Unavailable => error
      Ingestion.staged.where(id: operation.id).delete_all if operation && !error.is_a?(Unavailable)
      record_failure(FAILURE_CODES.fetch(error.class, "rejected"))
      raise
    rescue ActiveRecord::RecordNotFound
      record_failure("unavailable")
      raise Unavailable
    end

    private

    def record_failure(reason)
      IngestionFailure.record!(@user_id, reason)
    rescue ActiveRecord::ActiveRecordError
      Rails.logger.warn("Core ingestion failure could not be recorded")
    end

    def plain_tags(tags)
      raise Rejected unless tags.is_a?(String) && tags.valid_encoding? && tags.bytesize <= 2048
      list = Tag.scan_tags(tags)
      raise Rejected if list.length > 64 || list.any? { |tag|
        !tag.match?(/\A[\p{L}\p{N}_()\-]{1,80}\z/) || %w[hold unhold show hide s q e].include?(tag)
      }
      list.join(" ").presence || "tagme"
    end

    def authorize!
      user = User.lock.find_by(id: @user_id)
      raise Forbidden unless user&.is_member_or_higher? &&
        Account.lock.find_by(user_id: @user_id, state: "active")
      if @bearer_claims
        raise Forbidden unless Identity.verified(@bearer_claims).exists? && Identity.user_for(@bearer_claims)&.id == @user_id
      else
        session = Session.for_token(@token).lock.find_by(user_id: @user_id)
        raise Forbidden unless session && session.expires_at > Time.current && session.idle_until > Time.current
      end
      raise Forbidden if IpBans.where("? <<= ip_addr", @ip).where("expires_at IS NULL OR expires_at > ?", Time.current).exists?
      user
    end

    def check_daily_limit!(user)
      if user.is_member_or_lower? && Post.where(user_id: user.id).where("created_at > ?", 1.day.ago).count >= CONFIG["member_post_limit"]
        raise Limited
      end
    end

    def admit!(request_key, attributes, bytes)
      Ingestion.transaction(requires_new: true) do
        user = authorize!
        # Serialize only short admission decisions; bound even a prolonged
        # outage to 64 MiB of staged originals (4 MiB per account).
        Ingestion.connection.execute("SELECT pg_advisory_xact_lock(20261223, 1)")
        Ingestion.prune!
        op = Ingestion.find_by(user_id: user.id, request_key: request_key)
        if op
          raise Conflict unless attributes.all? { |name, value| op[name] == value }
          raise Conflict if op.post_id && !op.post.can_be_seen_by?(user)
          next op
        end

        check_daily_limit!(user)
        raise Limited if Ingestion.staged.where(user_id: user.id).count >= 4 || Ingestion.staged.count >= 64
        raise Conflict if Post.exists?(md5: Digest::MD5.hexdigest(bytes))
        now = Time.current
        Ingestion.create!(attributes.merge(original: bytes, user_id: user.id, request_key: request_key,
          created_at: now, expires_at: now + 10.minutes))
      end
    end

    def publish!(op, result)
      Ingestion.transaction(requires_new: true) do
        user = authorize!
        op.lock!
        if op.post_id
          raise Conflict unless op.post.can_be_seen_by?(user)
          next op
        end

        check_daily_limit!(user)
        raise Unavailable unless Digest::SHA256.hexdigest(op.original) == op.sha256
        post = create_native_post!(op, result, user)
        raise Unavailable unless IngestionGate.available? && op.expires_at > Time.current &&
          (Time.current - result.fetch(:verified_at)).between?(0, IngestionWorkers::MAX_AGE)
        authorize!
        op.update!(result.slice(:preview, :preview_sha256, :verified_at).merge(post_id: post.id))
        op
      end
    rescue ActiveRecord::RecordNotUnique
      raise Conflict
    end

    def create_native_post!(op, result, user)
      width, height = result.values_at(:width, :height)
      small = CONFIG["min_mpixels"] && width * height < CONFIG["min_mpixels"]
      status = user.is_privileged_or_higher? && !small ? "active" : "pending"
      if status == "pending" && CONFIG["max_pending_images"] && !user.is_contributor_or_higher? &&
          Post.where(user_id: user.id, status: "pending").count >= CONFIG["max_pending_images"]
        raise Limited
      end

      # Never run the native create callbacks (network, EXIF rewriting,
      # decode and file moves). Only these server-derived attributes may
      # bypass them. Run normal tag/history/cache callbacks as an update.
      id = Post.insert!({ user_id: user.id, ip_addr: @ip, rating: op.rating, status: status,
        file_ext: op.file_ext, file_size: op.byte_count, width: width, height: height,
        md5: Digest::MD5.hexdigest(op.original), crc32: Zlib.crc32(op.original) }, returning: [:id]).rows.first.first
      post = Post.find(id)
      raise Conflict if File.exist?(post.file_path) || File.exist?(post.preview_path)
      post.increment_count
      post.status_reason = "low-res" if small
      post.update!(tags: op.tags, updater_user_id: user.id, updater_ip_addr: @ip)
      post
    end
  end
end
