class CreateCoreIngestions < ActiveRecord::Migration[8.1]
  def up
    # PostgreSQL is both the bounded quarantine and the original store. No
    # file is ever copied into public/data, including on a failed commit.
    create_table :core_ingestions, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.integer :user_id, null: false
      t.text :request_key, null: false
      t.text :sha256, null: false
      t.integer :byte_count, null: false
      t.binary :original, null: false
      t.text :file_ext, null: false
      t.text :tags, null: false
      t.text :rating, null: false
      t.datetime :created_at, null: false
      t.datetime :expires_at, null: false
      t.integer :post_id
      t.binary :preview
      t.text :preview_sha256
      t.datetime :verified_at
      t.index [:user_id, :request_key], unique: true
      t.index :post_id, unique: true
      t.index :sha256, unique: true, where: "post_id IS NOT NULL"
      t.index :expires_at, where: "post_id IS NULL"
      t.check_constraint <<~SQL, name: "core_ingestion_original"
        byte_count BETWEEN 1 AND 1048576 AND byte_count = octet_length(original)
        AND sha256 = encode(sha256(original), 'hex')
        AND request_key ~ '^[0-9a-f]{64}$' AND file_ext IN ('jpg','png','gif','webp')
        AND rating IN ('s','q','e') AND octet_length(tags) <= 2048
        AND expires_at > created_at AND expires_at <= created_at + interval '10 minutes'
      SQL
      t.check_constraint <<~SQL, name: "core_ingestion_publication"
        (post_id IS NULL AND verified_at IS NULL AND preview IS NULL AND preview_sha256 IS NULL)
        OR (post_id IS NOT NULL AND verified_at IS NOT NULL AND verified_at < expires_at
            AND preview IS NOT NULL AND octet_length(preview) BETWEEN 1 AND 262144
            AND preview_sha256 IS NOT NULL AND preview_sha256 = encode(sha256(preview), 'hex'))
      SQL
    end
    add_foreign_key :core_ingestions, :core_accounts, column: :user_id, primary_key: :user_id
    add_foreign_key :core_ingestions, :posts, column: :post_id

    execute <<~SQL
      CREATE FUNCTION core_ingestion_transition() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'INSERT' THEN
          IF NEW.post_id IS NULL THEN RETURN NEW; END IF;
        ELSIF OLD.post_id IS NULL THEN
          IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
          IF NEW.post_id IS NOT NULL AND
             (NEW.id, NEW.user_id, NEW.request_key, NEW.sha256, NEW.byte_count, NEW.original,
              NEW.file_ext, NEW.tags, NEW.rating, NEW.created_at, NEW.expires_at) IS NOT DISTINCT FROM
             (OLD.id, OLD.user_id, OLD.request_key, OLD.sha256, OLD.byte_count, OLD.original,
              OLD.file_ext, OLD.tags, OLD.rating, OLD.created_at, OLD.expires_at)
             AND NEW.expires_at > clock_timestamp() AT TIME ZONE 'UTC'
             AND EXISTS (SELECT 1 FROM posts WHERE id = NEW.post_id AND user_id = NEW.user_id
               AND file_ext = NEW.file_ext AND file_size = NEW.byte_count AND md5 = md5(NEW.original))
          THEN RETURN NEW; END IF;
        END IF;
        RAISE EXCEPTION 'Invalid ingestion transition';
      END;
      $$;
      CREATE TRIGGER core_ingestion_guard BEFORE INSERT OR UPDATE OR DELETE ON core_ingestions
        FOR EACH ROW EXECUTE FUNCTION core_ingestion_transition();

      CREATE FUNCTION core_ingestion_post_guard() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF EXISTS (SELECT 1 FROM core_ingestions WHERE post_id = OLD.id) THEN
          RAISE EXCEPTION 'Published media binding is immutable';
        END IF;
        RETURN NEW;
      END;
      $$;
      CREATE TRIGGER core_ingestion_post_binding
        BEFORE UPDATE OF md5, file_size, file_ext, width, height, crc32 ON posts
        FOR EACH ROW WHEN ((OLD.md5, OLD.file_size, OLD.file_ext, OLD.width, OLD.height, OLD.crc32)
          IS DISTINCT FROM (NEW.md5, NEW.file_size, NEW.file_ext, NEW.width, NEW.height, NEW.crc32))
        EXECUTE FUNCTION core_ingestion_post_guard();
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Core ingestion records may contain the only originals"
  end
end
