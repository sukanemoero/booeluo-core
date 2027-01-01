module Core
  module TagLookup
    class VisibilityScanLimit < StandardError; end

    # Visibility may include a deployment-specific Ruby predicate. Bound the
    # scan and fail closed rather than returning global or partial counts.
    MAX_POSTS = 8192

    def self.search(query, limit, post_scope, &visible)
      aliases = TagAlias.where(is_pending: false)
      candidates = Tag.where.not(name: aliases.select(:name))
      unless query.empty?
        pattern = "%#{Tag.sanitize_sql_like(query)}%"
        candidates = candidates.where("tags.name ILIKE ?", pattern).or(
          candidates.where(id: aliases.where("tag_aliases.name ILIKE ?", pattern).select(:alias_id))
        )
      end
      posts = post_scope.where(id: candidates.joins(:_posts).select("posts.id"))
      counts = visible_counts(posts, &visible)
      rows = counts.keys.each_slice(512).flat_map { |names| candidates.where(name: names).to_a }
      rows = rows.sort_by { |tag| [-counts.fetch(tag.name), tag.name, tag.id] }.first(limit)
      aliases_by_id = aliases.where(alias_id: rows.map(&:id)).pluck(:alias_id, :name).group_by(&:first)
      rows.map do |tag|
        {
          id: tag.id, name: tag.name, tag_type: tag.tag_type, post_count: counts.fetch(tag.name),
          aliases: aliases_by_id.fetch(tag.id, []).map(&:last).uniq.sort
        }
      end
    end

    def self.types_for(names)
      types = Tag.where(name: names).pluck(:name, :tag_type).to_h
      aliases = TagAlias.where(is_pending: false, name: names).joins(:tag).pluck("tag_aliases.name", "tags.tag_type").to_h
      types.merge(aliases).transform_values { |type| Tag.type_name_from_value(type) }.compact
    end

    def self.visible_counts(posts)
      counts = Hash.new(0)
      posts.limit(MAX_POSTS + 1).find_each(batch_size: 256).with_index do |post, index|
        raise VisibilityScanLimit if index == MAX_POSTS
        next unless yield(post)

        Tag.scan_tags(post.cached_tags).each { |name| counts[name] += 1 }
      end
      counts
    end
    private_class_method :visible_counts
  end
end
