module Core
  class Collection < ApplicationRecord
    self.table_name = "core_collections"
    class KeyConflict < StandardError; end

    def self.visible_ids(actor, ids, lock: false)
      Post.where(id: ids).where.not(status: "deleted").order(:id).lock(lock).select do |post|
        post.can_be_seen_by?(actor) &&
          (!(post.is_pending? || post.is_held?) || post.user_id == actor.id || actor.is_janitor_or_higher?)
      end.map(&:id).to_set
    end

    def replace!(actor, input)
      label = input["name"]
      unless label.is_a?(String) && label.present? && label.length <= 100 && !label.match?(/[[:cntrl:]]/)
        raise Registry::Invalid
      end
      self.name = label.strip
      if kind == "smart"
        self.filters = PostFilters.validate!(input["filters"])
      else
        ids = input["post_ids"]
        cover = input["cover_post_id"]
        unless ids.is_a?(Array) && ids.size <= 500 && ids.uniq == ids &&
            ids.all? { |id| id.is_a?(Integer) && id.between?(1, 2**31 - 1) } &&
            (cover.nil? || (cover.is_a?(Integer) && ids.include?(cover)))
          raise Registry::Invalid
        end
        # Lock both versions in a consistent order. A redacted response must
        # never become a replacement request that silently drops hidden images.
        all_ids = post_ids | ids
        visible = self.class.visible_ids(actor, all_ids, lock: true)
        raise ActiveRecord::RecordNotFound unless all_ids.all? { |id| visible.include?(id) }
        self.post_ids = ids
        self.cover_post_id = cover
      end
      if persisted?
        raise Registry::Stale if generation >= 2**53 - 1
        self.generation += 1
      end
      save!
    rescue PostFilters::Invalid
      raise Registry::Invalid
    end

    def payload(actor, visible: nil)
      data = { id: id, name: name, generation: generation }
      return data.merge(filters: filters) if kind == "smart"

      visible ||= self.class.visible_ids(actor, post_ids)
      ids = post_ids.select { |post_id| visible.include?(post_id) }
      data.merge(post_ids: ids, post_count: ids.size, cover_post_id: (cover_post_id if visible.include?(cover_post_id)))
    end
  end
end
