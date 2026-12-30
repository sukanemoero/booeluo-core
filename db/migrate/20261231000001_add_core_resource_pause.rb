class AddCoreResourcePause < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      ALTER TABLE core_resources ADD COLUMN paused boolean NOT NULL DEFAULT false;
      ALTER TABLE core_audit_events DROP CONSTRAINT core_audit_events_action_check;
      ALTER TABLE core_audit_events ADD CONSTRAINT core_audit_events_action_check
        CHECK (action IN ('create', 'revise', 'activate', 'archive', 'grant', 'revoke', 'rename', 'pause', 'resume'));
      ALTER TABLE core_authz_outbox DROP CONSTRAINT core_authz_outbox_event_type_check;
      ALTER TABLE core_authz_outbox ADD CONSTRAINT core_authz_outbox_event_type_check
        CHECK (event_type IN ('grant.granted', 'grant.revoked', 'resource.archived',
          'resource.paused', 'resource.resumed', 'account.suspended', 'identity.unlinked',
          'group.member_removed', 'source.invalidated'));
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Retain resource holds and authorization history"
  end
end
