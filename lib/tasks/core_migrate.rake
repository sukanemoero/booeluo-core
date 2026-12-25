namespace :core do
  desc "Seed an empty database from db/structure.sql without psql, then run pending migrations"
  task migrate: :environment do
    pool = ActiveRecord::Base.connection_pool
    unless pool.schema_migration.table_exists?
      pool.with_connection do |connection|
        # Rails would shell out to psql here. Reuse the verified libpq connection instead.
        connection.transaction do
          relations = connection.select_value(<<~SQL)
            SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public'
          SQL
          abort "Refusing to seed a non-empty database without schema_migrations" unless relations.zero?
          connection.raw_connection.exec(Rails.root.join("db/structure.sql").read)
        end
      end
      # structure.sql changes session settings such as search_path.
      pool.disconnect!
    end
    Rake::Task["db:migrate"].invoke
  end
end
