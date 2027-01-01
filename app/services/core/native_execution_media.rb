module Core
  # Registry redemption is not media consent. Bind exact owned originals
  # using a fresh human token and the same verified Backend workload.
  class NativeExecutionMedia
    class Conflict < StandardError; end
    TYPES = { "jpg" => "image/jpeg", "png" => "image/png", "webp" => "image/webp", "gif" => "image/gif" }.freeze
    MAX_BYTES = 16 * 1024 * 1024
    JOB = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
    SNAPSHOT = /\Asha256:[0-9a-f]{64}\z/

    def self.describe!(actor, post_id)
      post = Post.find(post_id)
      raise ActiveRecord::RecordNotFound unless actor&.is_member_or_higher? &&
        post.user_id == actor.id && %w[active pending].include?(post.status) &&
        !post.is_held? && post.can_be_seen_by?(actor)
      op = Ingestion.select(:id, :post_id, :user_id, :file_ext, :byte_count, :sha256, :verified_at)
        .find_by!(post_id: post.id, user_id: actor.id)
      unless op.verified_at && op.byte_count.between?(1, MAX_BYTES) && op.byte_count == post.file_size &&
          op.file_ext == post.file_ext && TYPES.key?(op.file_ext) &&
          post.md5.match?(/\A[0-9a-f]{32}\z/) && op.sha256.match?(/\A[0-9a-f]{64}\z/)
        raise Conflict
      end
      { "schema_version" => 1, "post_id" => post.id, "ingestion_id" => op.id,
        "media_revision" => 1, "sha256" => op.sha256, "md5" => post.md5,
        "file_size" => op.byte_count, "content_type" => TYPES.fetch(op.file_ext),
        "verified_at" => op.verified_at.utc.iso8601(6) }
    end

    def self.metadata_for(actor, post_ids)
      return {} unless actor&.is_member_or_higher? && post_ids.any?

      posts = Post.where(id: post_ids, user_id: actor.id, status: %w[active pending], is_held: false)
        .select(:id, :user_id, :status, :is_held, :width, :height, :rating, :cached_tags)
        .index_by(&:id)
      result = {}
      posts.each do |pid, post|
        next unless post.can_be_seen_by?(actor)
        result[pid.to_s] = {
          "post_id" => pid,
          "width" => post.width,
          "height" => post.height,
          "rating" => post.rating,
          "tags" => Tag.scan_tags(post.cached_tags.to_s).uniq.sort
        }
      end
      result
    end

    # Go's RFC3339Nano encoder can omit trailing fractional zeros.
    def self.canonical_source!(source)
      raise Conflict unless source.is_a?(Hash) && source["verified_at"].is_a?(String) &&
        source["post_id"].is_a?(Integer) && source["post_id"].between?(1, 2**63 - 1)
      source.merge("verified_at" => Time.iso8601(source["verified_at"]).utc.iso8601(6))
    rescue ArgumentError
      raise Conflict
    end

    def self.bound?(job_id)
      job_id.is_a?(String) && JOB.match?(job_id) && NativeExecutionSource.exists?(job_id: job_id)
    end

    def self.peer!(cert)
      sans = ExecutionGrant.peer_uri_sans(cert)
      raise Oidc::Error unless sans.length == 1 && ExecutionGrant.allowed_act_subs.include?(sans.first)
      sans.first
    end

    def self.bind!(job_id:, snapshot_id:, source:, claims:, peer_cert:, secondary_source: nil)
      workload = peer!(peer_cert)
      raise Oidc::Error unless (ENV["CORE_EXECUTION_REQUIRE_AAL2"] == "0" || claims["acr"] == "aal2") &&
        claims["scope"].to_s.split.include?("core.registry.use")
      raise Conflict unless job_id.is_a?(String) && JOB.match?(job_id) &&
        snapshot_id.is_a?(String) && SNAPSHOT.match?(snapshot_id)
      source = canonical_source!(source)
      secondary = secondary_source.nil? ? nil : canonical_source!(secondary_source)
      raise Conflict if secondary && secondary.fetch("post_id") == source.fetch("post_id")
      actor = Identity.user_for(claims)
      raise ActiveRecord::RecordNotFound unless actor&.is_member_or_higher?
      identity = { subject_issuer: claims.fetch("iss"), subject_id: claims.fetch("sub"),
        actor_id: actor.id, workload_identity: workload, snapshot_id: snapshot_id }
      NativeExecutionSource.transaction do
        lock_ids = [source.fetch("post_id"), secondary&.fetch("post_id")].compact.uniq.sort
        lock_ids.each { |pid| Post.lock.find(pid) }
        raise Conflict unless describe!(actor, source.fetch("post_id")) == source
        if secondary
          raise Conflict unless describe!(actor, secondary.fetch("post_id")) == secondary
        end
        existing = NativeExecutionSource.find_by(job_id: job_id)
        if existing
          raise Conflict unless identity.all? { |k, v| existing.public_send(k) == v } && existing.source == source
          existing_slot = NativeExecutionSourceSlot.find_by(job_id: job_id, slot: "secondary")
          if secondary
            raise Conflict unless existing_slot && existing_slot.source == secondary &&
              identity.all? { |k, v| existing_slot.public_send(k) == v }
          elsif existing_slot
            raise Conflict
          end
          raise ActiveRecord::RecordNotFound unless live?(existing) && (!existing_slot || live?(existing_slot))
          next [existing, existing_slot]
        end
        redemption = ExecutionRedemption.where(identity.merge(job_id: job_id)).order(created_at: :desc).first!
        root = Revision.find(redemption.revision_id)
        raise Conflict unless root.kind == "profile" && redemption.revision_ids.is_a?(Array) && redemption.revision_ids.any?
        candidate = NativeExecutionSource.new(identity.merge(job_id: job_id,
          trash_generation: binding_generation!(source, redemption),
          revision_ids: redemption.revision_ids.sort, source: source))
        raise ActiveRecord::RecordNotFound unless live?(candidate)
        candidate.save!
        slot_record = nil
        if secondary
          slot_record = NativeExecutionSourceSlot.new(identity.merge(job_id: job_id, slot: "secondary",
            trash_generation: binding_generation!(secondary, redemption),
            revision_ids: redemption.revision_ids.sort, source: secondary))
          raise ActiveRecord::RecordNotFound unless live?(slot_record)
          slot_record.save!
        end
        [candidate, slot_record]
      end
    rescue ActiveRecord::RecordNotUnique
      raise Conflict
    end

    # A grant issued before restoration must not create a new binding either.
    # JWT iat only has second precision; fail closed for that entire second.
    def self.binding_generation!(source, redemption)
      entry = TrashEntry.latest(source.fetch("post_id"))
      return 0 unless entry

      raise ActiveRecord::RecordNotFound unless entry.restored_at && redemption.grant_issued_at &&
        redemption.grant_issued_at > entry.restored_at.to_i
      entry.generation
    end
    private_class_method :binding_generation!

    def self.live?(binding)
      identity = Identity.linked.find_by(issuer: binding.subject_issuer, subject: binding.subject_id)
      return false unless identity&.user_id == binding.actor_id
      check = ExecutionGrant.authorize_pinned!(subject_issuer: binding.subject_issuer,
        subject_id: binding.subject_id, revision_ids: binding.revision_ids, job_id: binding.job_id)
      post_id = binding.source.fetch("post_id")
      return false unless check.fetch(:authorized) && describe!(User.find(binding.actor_id), post_id) == binding.source

      entry = TrashEntry.latest(post_id)
      entry ? entry.restored_at.present? && entry.generation == binding.trash_generation : binding.trash_generation.zero?
    rescue ActiveRecord::RecordNotFound, Conflict
      false
    end

    def self.authorized?(job_id:, snapshot_id:, source:, subject_issuer:, subject_id:, revision_ids:, peer_cert:, secondary_source: nil)
      workload = peer!(peer_cert)
      return false unless job_id.is_a?(String) && JOB.match?(job_id) &&
        revision_ids.is_a?(Array) && revision_ids.all? { |id| id.is_a?(Integer) }
      binding = NativeExecutionSource.find_by(job_id: job_id)
      return false unless binding.present? && binding.snapshot_id == snapshot_id &&
        binding.source == canonical_source!(source) &&
        binding.subject_issuer == subject_issuer && binding.subject_id == subject_id &&
        binding.workload_identity == workload && binding.revision_ids == revision_ids.uniq.sort && live?(binding)

      slot = NativeExecutionSourceSlot.find_by(job_id: job_id, slot: "secondary")
      if secondary_source || slot
        return false unless slot.present? && secondary_source.present? &&
          slot.snapshot_id == snapshot_id && slot.source == canonical_source!(secondary_source) &&
          slot.subject_issuer == subject_issuer && slot.subject_id == subject_id &&
          slot.workload_identity == workload && slot.revision_ids == revision_ids.uniq.sort && live?(slot)
      end
      true
    rescue Oidc::Error, Conflict
      false
    end

    def self.original!(job_id:, peer_cert:, slot: "primary")
      workload = peer!(peer_cert)
      raise ActiveRecord::RecordNotFound unless job_id.is_a?(String) && JOB.match?(job_id) &&
        %w[primary secondary].include?(slot)
      primary = NativeExecutionSource.find(job_id)
      secondary = NativeExecutionSourceSlot.find_by(job_id: job_id, slot: "secondary")
      binding = slot == "secondary" ? secondary : primary
      raise ActiveRecord::RecordNotFound unless binding

      NativeExecutionSource.transaction do
        # A compare job is a single authorization. Deletion of either input
        # revokes access to both originals. Use the same lock order as bind!.
        inputs = [primary, secondary].compact
        inputs.map { |input| input.source.fetch("post_id") }.sort.each { |id| Post.lock.find(id) }
        raise ActiveRecord::RecordNotFound unless inputs.all? { |input| input.workload_identity == workload && live?(input) }
        source = binding.source
        op = Ingestion.find_by!(id: source.fetch("ingestion_id"), post_id: source.fetch("post_id"), user_id: binding.actor_id)
        bytes = op.original
        raise Conflict unless bytes.present? && bytes.bytesize == source.fetch("file_size") &&
          bytes.bytesize <= MAX_BYTES && Digest::SHA256.hexdigest(bytes) == source.fetch("sha256")
        [source, bytes]
      end
    end
  end
end
