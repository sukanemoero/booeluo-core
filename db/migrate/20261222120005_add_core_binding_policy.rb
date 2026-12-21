class AddCoreBindingPolicy < ActiveRecord::Migration[8.1]
  def up
    add_column :core_profile_bindings, :required, :boolean, null: false, default: true
    add_column :core_profile_bindings, :overrides, :jsonb, null: false, default: {}
    add_check_constraint :core_profile_bindings,
      "jsonb_typeof(overrides) = 'object' AND octet_length(overrides::text) <= 1024",
      name: "core_profile_binding_overrides"
  end
  def down
    raise ActiveRecord::IrreversibleMigration, "Removing binding policies would change immutable revisions"
  end
end
