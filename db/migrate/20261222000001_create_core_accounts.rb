class CreateCoreAccounts < ActiveRecord::Migration[8.1]
  def change
    create_table :core_accounts, id: false, primary_key: :user_id do |t|
      t.integer :user_id, null: false, primary_key: true
      t.text :state, null: false, default: "pending"
      t.timestamps
      t.check_constraint "state IN ('pending', 'active', 'failed', 'suspended')", name: "core_account_state"
    end
    add_foreign_key :core_accounts, :users, column: :user_id

    create_table :core_identities do |t|
      t.integer :user_id, null: false
      t.text :issuer, null: false
      t.text :subject, null: false
      t.datetime :created_at, null: false
      t.index [:issuer, :subject], unique: true
      t.index [:user_id, :issuer], unique: true
      t.check_constraint "length(issuer) BETWEEN 1 AND 512 AND length(subject) BETWEEN 1 AND 255", name: "core_identity_bounds"
    end
    add_foreign_key :core_identities, :core_accounts, column: :user_id, primary_key: :user_id

    reversible do |direction|
      direction.up do
        execute <<~SQL
          CREATE FUNCTION core_immutable_record() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN
            RAISE EXCEPTION 'Core historical record is immutable';
          END;
          $$;
          CREATE TRIGGER core_identity_immutable BEFORE UPDATE OR DELETE ON core_identities
            FOR EACH ROW EXECUTE FUNCTION core_immutable_record();
        SQL
      end
      direction.down do
        execute "DROP TRIGGER core_identity_immutable ON core_identities; DROP FUNCTION core_immutable_record();"
      end
    end

    create_table :core_sessions do |t|
      t.integer :user_id, null: false, index: true
      t.string :token_digest, limit: 64, null: false, index: { unique: true }
      t.datetime :expires_at, null: false, index: true
      t.datetime :idle_until, null: false
    end
    add_foreign_key :core_sessions, :core_accounts, column: :user_id, primary_key: :user_id, on_delete: :cascade
  end
end
