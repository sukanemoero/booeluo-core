module Core
  class Revision < ApplicationRecord
    self.table_name = "core_revisions"
    self.filter_attributes += [:settings]

    belongs_to :resource, class_name: "Core::Resource"
    belongs_to :dependency, class_name: "Core::Revision", optional: true

    def dependencies
      return [dependency] if dependency_id
      return [] unless kind == "profile"

      Core::Revision.where(id: Core::ProfileBinding.where(profile_revision_id: id).select(:model_revision_id)).to_a
    end
  end
end
