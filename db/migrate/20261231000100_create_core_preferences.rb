class CreateCorePreferences < ActiveRecord::Migration[8.1]
  def change
    create_table :core_preferences, id: false do |t|
      t.integer :user_id, primary_key: true
      t.bigint :generation, null: false, default: 1
      t.string :display_name, limit: 64
      t.integer :avatar_post_id
      t.string :theme, null: false, default: "system"
      t.string :density, null: false, default: "normal"
      t.string :rating_display, null: false, default: "conceal_high"
      t.timestamps
      t.check_constraint "generation BETWEEN 1 AND 9007199254740991 AND theme IN ('system','light','dark')
        AND density IN ('normal','compact','technical') AND rating_display IN ('show','conceal_high','conceal_unrated')",
        name: "core_preferences_values"
      t.index :avatar_post_id
    end
    add_foreign_key :core_preferences, :core_accounts, column: :user_id, primary_key: :user_id
    add_foreign_key :core_preferences, :posts, column: :avatar_post_id, on_delete: :nullify
  end
end
