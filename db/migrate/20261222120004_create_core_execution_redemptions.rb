class CreateCoreExecutionRedemptions < ActiveRecord::Migration[8.1]
  def change
    create_table :core_execution_redemptions, id: false, primary_key: :token_digest do |t|
      t.string :token_digest, null: false, limit: 64, primary_key: true
      t.integer :actor_id, null: false, index: true
      t.bigint :resource_id, null: false
      t.bigint :revision_id, null: false
      t.datetime :expires_at, null: false, index: true
      t.datetime :created_at, null: false
      t.index [:resource_id, :revision_id]
      t.check_constraint "token_digest ~ '^[0-9a-f]{64}$'", name: "core_execution_digest"
    end
    add_foreign_key :core_execution_redemptions, :core_accounts, column: :actor_id, primary_key: :user_id
    add_foreign_key :core_execution_redemptions, :core_revisions, column: [:resource_id, :revision_id],
      primary_key: [:resource_id, :id]
  end
end
