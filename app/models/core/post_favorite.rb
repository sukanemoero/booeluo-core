module Core
  class PostFavorite < ApplicationRecord
    self.table_name = "core_post_favorites"

    # Preserve legacy favorite votes, unless the caller explicitly set a
    # different state. Rating and favoriting can then change independently.
    def self.filter(posts, actor_id)
      choices = where(user_id: actor_id)
      votes = PostVote.where(user_id: actor_id, score: 3)
      posts.where(id: choices.where(favorite: true).select(:post_id)).or(
        posts.where(id: votes.select(:post_id)).where.not(id: choices.where(favorite: false).select(:post_id))
      )
    end
  end
end
