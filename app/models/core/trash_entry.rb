module Core
  class TrashEntry < ApplicationRecord
    self.table_name = "core_trash_entries"
    self.filter_attributes += [:reason, :request_digest]
    belongs_to :post, class_name: "::Post"

    class Conflict < StandardError; end

    # Published bytes and their checksums are immutable. Page on metadata only;
    # rehash both objects in PostgreSQL at each transition under the post lock.
    def self.publications
      Ingestion.joins(:post).where.not(verified_at: nil).where.not(preview_sha256: nil)
        .where("posts.user_id = core_ingestions.user_id AND posts.file_ext = core_ingestions.file_ext
          AND posts.file_size = core_ingestions.byte_count AND posts.is_held IS FALSE")
    end

    def self.recoverable
      deleted = publications.where(posts: { status: "deleted" }).select(:post_id)
      where(restored_at: nil, post_id: deleted).where("expires_at IS NULL OR expires_at > ?", Time.current).preload(:post)
    end

    def self.verify_storage!(post)
      valid = publications.where(post_id: post.id).where(<<~SQL).exists?
        core_ingestions.byte_count = octet_length(core_ingestions.original)
        AND posts.md5 = md5(core_ingestions.original)
        AND core_ingestions.sha256 = encode(sha256(core_ingestions.original), 'hex')
        AND core_ingestions.preview_sha256 = encode(sha256(core_ingestions.preview), 'hex')
      SQL
      raise Conflict, "media_source_conflict" unless valid
    end

    # Called with the Post locked, including when binding execution media.
    def self.latest(post_id)
      where(post_id: post_id).order(generation: :desc).first
    end

    def self.soft_delete!(post, actor, key, reason)
      cycle = latest(post.id)
      raise ActiveRecord::RecordNotFound if post.is_deleted? && (!cycle || cycle.restored_at)
      raise ActiveRecord::RecordNotFound unless Ingestion.exists?(post_id: post.id)

      digest = Digest::SHA256.hexdigest(key)
      replay = find_by(deleted_by_id: actor.id, request_digest: digest)
      if replay
        unless replay == cycle && replay.reason == reason && post.is_deleted? && !replay.restored_at
          raise Conflict, "idempotency_conflict"
        end
        replay.check_retention!
        verify_storage!(post)
        return replay
      end
      raise Conflict, "stale_generation" if post.is_deleted? || (cycle && !cycle.restored_at)

      verify_storage!(post)
      generation = (cycle&.generation || 0) + 2
      raise Conflict, "stale_generation" if generation > 2**53 - 1

      entry = create!(post: post, generation: generation, previous_status: post.status, reason: reason,
        request_digest: digest, deleted_by_id: actor.id, deleted_at: Time.current)
      # Post#delete transfers votes to the parent. Keep the native status,
      # change sequence, parent and cache callbacks without that destructive step.
      post.clear_avatars
      post.update!(status: "deleted")
      post.decrement_count
      AuthzOutboxEvent.emit!("source.invalidated", user_id: post.user_id, generation: generation)
      entry
    end

    def self.restore!(post, actor, generation)
      entry = latest(post.id)
      raise ActiveRecord::RecordNotFound unless entry
      unless post.is_deleted? && !entry.restored_at && entry.generation == generation
        raise Conflict, "stale_generation"
      end
      verify_storage!(post)
      now = Time.current
      entry.check_retention!(now)
      entry.update!(restored_by_id: actor.id, restored_at: now)
      post.update!(status: entry.previous_status)
      post.increment_count
      raise ActiveRecord::RecordNotFound unless post.reload.status == entry.previous_status && post.can_be_seen_by?(actor)

      { post_id: post.id, restored: true, analysis_state: "unknown" }
    end

    def check_retention!(now = Time.current)
      raise Conflict, "trash_expired" if expires_at && expires_at <= now
    end

    def payload
      { post_id: post_id, generation: generation, deleted_at: deleted_at.utc.iso8601(6),
        restorable: true, expires_at: expires_at&.utc&.iso8601(6) }
    end
  end
end
