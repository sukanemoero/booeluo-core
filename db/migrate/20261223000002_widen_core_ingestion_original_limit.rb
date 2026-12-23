class WidenCoreIngestionOriginalLimit < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      ALTER TABLE core_ingestions DROP CONSTRAINT core_ingestion_original;
      ALTER TABLE core_ingestions ADD CONSTRAINT core_ingestion_original CHECK (
        byte_count BETWEEN 1 AND 67108864 AND byte_count = octet_length(original)
        AND sha256 = encode(sha256(original), 'hex')
        AND request_key ~ '^[0-9a-f]{64}$' AND file_ext IN ('jpg','png','gif','webp')
        AND rating IN ('s','q','e') AND octet_length(tags) <= 2048
        AND expires_at > created_at AND expires_at <= created_at + interval '10 minutes'
      );
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Widening core_ingestion_original limit is irreversible"
  end
end
