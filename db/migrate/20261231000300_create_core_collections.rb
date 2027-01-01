class CreateCoreCollections < ActiveRecord::Migration[8.1]
  def change
    # Legacy Pool.is_public controls edits, not visibility. These lists must
    # never be discoverable through public Pool.show or its membership links.
    create_table :core_collections do |t|
      t.integer :user_id, null: false
      t.string :kind, null: false
      t.string :name, limit: 100, null: false
      t.bigint :generation, null: false, default: 1
      t.integer :post_ids, array: true, null: false, default: []
      t.integer :cover_post_id
      t.jsonb :filters
      t.string :request_key, null: false
      t.string :request_digest, null: false
      t.timestamps
      t.index [:user_id, :kind, :id]
      t.index [:user_id, :kind, :request_key], unique: true
      t.check_constraint "generation BETWEEN 1 AND 9007199254740991 AND length(name) > 0 AND (
        (kind = 'manual' AND filters IS NULL AND cardinality(post_ids) <= 500
          AND (cover_post_id IS NULL OR cover_post_id = ANY(post_ids))) OR
        (kind = 'smart' AND cardinality(post_ids) = 0 AND cover_post_id IS NULL
          AND filters IS NOT NULL AND jsonb_typeof(filters) = 'object'))", name: "core_collection_shape"
    end
    add_foreign_key :core_collections, :core_accounts, column: :user_id, primary_key: :user_id
  end
end
