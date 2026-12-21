class AddCoreIngestionFailures < ActiveRecord::Migration[8.1]
  def change
    create_table :core_ingestion_failures do |t|
      t.integer :user_id, null: false
      t.string :reason, null: false, limit: 20
      t.datetime :bucket, null: false, index: true
      t.integer :occurrences, null: false, default: 1
      t.index [:user_id, :reason, :bucket], unique: true
      t.check_constraint "reason IN ('rejected','conflict','forbidden','limit','unavailable') AND occurrences > 0",
        name: "core_ingestion_failure_reason"
    end
    add_foreign_key :core_ingestion_failures, :core_accounts, column: :user_id, primary_key: :user_id
  end
end
