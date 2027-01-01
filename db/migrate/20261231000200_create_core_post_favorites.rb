class CreateCorePostFavorites < ActiveRecord::Migration[8.1]
  def change
    create_table :core_post_favorites, primary_key: [:user_id, :post_id] do |t|
      t.references :user, type: :integer, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :post, type: :integer, null: false, foreign_key: { on_delete: :cascade }
      t.boolean :favorite, null: false
    end
  end
end
