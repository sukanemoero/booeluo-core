class CreateCoreTrashEntries < ActiveRecord::Migration[8.1]
  def up
    create_table :core_trash_entries do |t|
      t.integer :post_id, null: false
      t.bigint :generation, null: false
      t.string :previous_status, null: false
      t.integer :deleted_by_id, null: false
      t.datetime :deleted_at, null: false
      t.datetime :expires_at
      t.string :reason, limit: 256, null: false
      t.string :request_digest, limit: 64, null: false
      t.integer :restored_by_id
      t.datetime :restored_at
      t.index [:deleted_by_id, :request_digest], unique: true
      t.index [:post_id, :generation], unique: true
      t.index :post_id, unique: true, where: "restored_at IS NULL"
      t.index :id, where: "restored_at IS NULL", name: "core_trash_open_page"
      t.check_constraint <<~SQL, name: "core_trash_cycle"
        generation BETWEEN 2 AND 9007199254740991 AND previous_status IN ('active', 'pending')
        AND request_digest ~ '^[0-9a-f]{64}$' AND length(reason) > 0
        AND (expires_at IS NULL OR expires_at > deleted_at)
        AND ((restored_at IS NULL) = (restored_by_id IS NULL))
        AND (restored_at IS NULL OR (restored_at >= deleted_at AND (expires_at IS NULL OR restored_at < expires_at)))
      SQL
    end
    # The unique published ingestion binding is immutable and in turn references posts.
    add_foreign_key :core_trash_entries, :core_ingestions, column: :post_id, primary_key: :post_id
    [:deleted_by_id, :restored_by_id].each do |column|
      add_foreign_key :core_trash_entries, :core_accounts, column: column, primary_key: :user_id
    end

    # Existing immutable pins predate all trash cycles. Keep the authorization
    # epoch separate from the immutable content descriptor (media_revision 1).
    add_column :core_native_execution_sources, :trash_generation, :bigint, null: false, default: 0
    add_column :core_native_execution_source_slots, :trash_generation, :bigint, null: false, default: 0
    add_column :core_execution_redemptions, :grant_issued_at, :bigint

    # Legacy approve/undelete methods force "active", bypassing the original
    # moderation state, retention and CAS. Only the checked restore closes a cycle.
    execute <<~SQL
      CREATE FUNCTION core_trash_post_guard() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF EXISTS (SELECT 1 FROM core_trash_entries WHERE post_id = OLD.id AND restored_at IS NULL) THEN
          RAISE EXCEPTION 'Open Core trash entry requires verified restore';
        END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER core_trash_status BEFORE UPDATE OF status ON posts
        FOR EACH ROW WHEN (OLD.status = 'deleted' AND NEW.status <> 'deleted')
        EXECUTE FUNCTION core_trash_post_guard();
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Discarding trash history could reactivate revoked media grants"
  end
end
