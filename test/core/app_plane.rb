def assert!(condition, message)
  raise message unless condition
end

def assert_raises(klass, message)
  yield
  raise "#{message}: expected #{klass}"
rescue klass
  true
end

# 1. RegistryConfig extended schema & secret rejection
conn = Core::RegistryConfig.validate!("connection", {
  "schema_version" => 1,
  "protocol" => "https-json",
  "endpoint" => "https://api.example.com/v1",
  "credential_ref" => "security:conn-test-1",
  "credential_version" => 2,
  "tls_ca_ref" => "security:ca-1",
  "tls_client_cert_ref" => "security:cert-1",
  "tls_client_key_ref" => "security:key-1",
  "tls_policy_version" => 1,
  "endpoint_policy" => "public",
  "rate_limit_rpm" => 60,
  "max_concurrency" => 4,
  "budget_usd_daily" => 10.5,
  "zero_data_retention" => true,
  "capabilities" => ["vision", "embeddings", "content_rating"]
})
assert!(conn["endpoint_policy"] == "public", "endpoint_policy preserved")

pub = Core::RegistryConfig.public_settings("connection", conn, endpoint: true)
assert!(!pub.key?("tls_ca_ref") && !pub.key?("tls_client_key_ref") && !pub.key?("credential_version"),
  "public_settings must redact TLS/version refs")
assert!(pub["credential_configured"] == true, "credential_configured should be true")

editor = Core::RegistryConfig.editor_settings("connection", conn)
assert!(editor["tls_ca_ref"] == "security:ca-1" && editor["credential_version"] == 2,
  "editor_settings preserves non-secret refs")

assert_raises(Core::Registry::Invalid, "reject partial mTLS pair") do
  Core::RegistryConfig.validate!("connection", {
    "protocol" => "https-json",
    "endpoint" => "https://api.example.com/v1",
    "credential_ref" => "security:conn-test-2",
    "tls_client_cert_ref" => "security:cert-only"
  })
end

assert_raises(Core::Registry::Invalid, "reject raw secret key") do
  Core::RegistryConfig.validate!("connection", {
    "protocol" => "https-json",
    "endpoint" => "https://api.example.com/v1",
    "credential_ref" => "security:conn-test-3",
    "api_key" => "sk-should-be-rejected"
  })
end

# 2. HTTP loopback denied by default
prev_http = ENV["CORE_ALLOW_LOOPBACK_HTTP"]
begin
  ENV.delete("CORE_ALLOW_LOOPBACK_HTTP")
  assert_raises(Core::Registry::Invalid, "http-json denied without flag") do
    Core::RegistryConfig.validate!("connection", {
      "protocol" => "http-json",
      "endpoint" => "http://127.0.0.1:8080/v1"
    })
  end
  ENV["CORE_ALLOW_LOOPBACK_HTTP"] = "1"
  Core::RegistryConfig.validate!("connection", {
    "protocol" => "http-json",
    "endpoint" => "http://127.0.0.1:8080/v1"
  })
  assert_raises(Core::Registry::Invalid, "http-json rejects credentials") do
    Core::RegistryConfig.validate!("connection", {
      "protocol" => "http-json",
      "endpoint" => "http://127.0.0.1:8080/v1",
      "credential_ref" => "security:nope"
    })
  end
ensure
  prev_http.nil? ? ENV.delete("CORE_ALLOW_LOOPBACK_HTTP") : ENV["CORE_ALLOW_LOOPBACK_HTTP"] = prev_http
end

# 3. Bootstrap tables & authz outbox transactional checks
owner = User.create!(name: "ap_own_#{SecureRandom.hex(3)}", password_hash: "!", level: User.get_user_level(:admin))
member = User.create!(name: "ap_mem_#{SecureRandom.hex(3)}", password_hash: "!", level: User.get_user_level(:member))
Core::Account.create!(user_id: owner.id, state: "active")
Core::Account.create!(user_id: member.id, state: "active")
Core::Identity.create!(user_id: member.id, issuer: "https://auth.example.test/realms/booeluo", subject: "sub-#{member.id}")

reg = Core::Registry.new(owner)
conn_res, conn_rev = reg.create!(
  name: "TestConn-#{SecureRandom.hex(3)}",
  kind: "connection",
  settings: {
    "protocol" => "https-json",
    "endpoint" => "https://api.example.com/v1",
    "credential_ref" => "security:conn-test",
    "capabilities" => ["vision"]
  }
)
owned_cred_ref = conn_rev.settings.fetch("credential_ref")
reg.activate!(conn_res.id, generation: 0, revision_id: conn_rev.id)

# 3b. Generation-checked rename preserves identity, revisions, ownership, credential_ref, and ACL
rename_conn_res, rename_conn_rev = reg.create!(
  name: "BeforeRename-#{SecureRandom.hex(3)}",
  kind: "connection",
  settings: {
    "protocol" => "https-json",
    "endpoint" => "https://api.example.com/v1",
    "credential_ref" => "security:conn-rename",
    "capabilities" => ["vision"]
  }
)
rename_cred_ref = rename_conn_rev.settings.fetch("credential_ref")
reg.activate!(rename_conn_res.id, generation: 0, revision_id: rename_conn_rev.id)
reg.batch_change_grants!(rename_conn_res.id, generation: 1, ops: [
  { "action" => "grant", "permission" => "view", "user_id" => member.id },
  { "action" => "grant", "permission" => "use", "user_id" => member.id }
])
rev_count_before = Core::Revision.where(resource_id: rename_conn_res.id).count
renamed = reg.rename!(rename_conn_res.id, generation: 2, name: "AfterRename")
assert!(renamed.id == rename_conn_res.id, "rename preserves resource id")
assert!(renamed.name == "AfterRename", "rename updates display name")
assert!(renamed.generation == 3, "rename increments generation")
assert!(renamed.owner_id == owner.id, "rename preserves owner_id")
assert!(renamed.active_revision_id == rename_conn_rev.id, "rename preserves active_revision_id")
assert!(Core::Revision.where(resource_id: rename_conn_res.id).count == rev_count_before, "rename does not create a revision")
assert!(Core::ResourceCredential.find_by!(resource_id: rename_conn_res.id).credential_ref == rename_cred_ref, "rename preserves credential_ref")
assert!(Core::AuditEvent.exists?(resource_id: rename_conn_res.id, action: "rename", generation: 3, revision_id: nil), "rename records audit event")
assert!(reg.effective_permissions_for(rename_conn_res.id, target_user_id: member.id)[:effective_permissions].sort == %w[use view], "rename preserves grants")

# Stale generation rejected with no side effects
assert_raises(Core::Registry::Stale, "stale generation rename rejected") do
  reg.rename!(rename_conn_res.id, generation: 2, name: "ShouldFailStale")
end
assert!(Core::Resource.find(rename_conn_res.id).name == "AfterRename", "stale rename has no side effects")

# Invalid names rejected
["", "  padded", "padded  ", "bad\nname", "x" * 121].each do |bad_name|
  assert_raises(Core::Registry::Invalid, "invalid name rejected: #{bad_name.inspect}") do
    reg.rename!(rename_conn_res.id, generation: 3, name: bad_name)
  end
end

# Unauthorized member (view/use only) cannot rename
member_reg = Core::Registry.new(member)
assert_raises(ActiveRecord::RecordNotFound, "unauthorized rename denied") do
  member_reg.rename!(rename_conn_res.id, generation: 3, name: "MemberHijack")
end
assert!(Core::Resource.find(rename_conn_res.id).name == "AfterRename", "unauthorized rename has no side effects")

# Archived resource cannot be renamed
reg.archive!(rename_conn_res.id, generation: 3)
assert_raises(ActiveRecord::RecordNotFound, "archived rename denied") do
  reg.rename!(rename_conn_res.id, generation: 4, name: "ArchivedRename")
end

# 4. Grant view + use to member via batch_change_grants!
outbox_before = Core::AuthzOutboxEvent.maximum(:id) || 0
reg.batch_change_grants!(conn_res.id, generation: 1, ops: [
  { "action" => "grant", "permission" => "view", "user_id" => member.id },
  { "action" => "grant", "permission" => "use", "user_id" => member.id }
])
assert!(Core::AuthzOutboxEvent.where("id > ? AND event_type = ?", outbox_before, "grant.granted").count == 2,
  "batch_change_grants emits outbox events")

# New revision activated does NOT break historic pin authorization
conn_res.reload
_, conn_rev2 = reg.revise!(conn_res.id, generation: conn_res.generation, settings: {
  "protocol" => "https-json",
  "endpoint" => "https://api2.example.com/v1",
  "credential_ref" => owned_cred_ref,
  "capabilities" => ["vision"]
})
conn_res.reload
reg.activate!(conn_res.id, generation: conn_res.generation, revision_id: conn_rev2.id)

authz_ok = Core::ExecutionGrant.authorize_pinned!(
  subject_issuer: "https://auth.example.test/realms/booeluo",
  subject_id: "sub-#{member.id}",
  revision_ids: [conn_rev.id],
  job_id: "job-historic-1"
)
assert!(authz_ok[:authorized] == true, "historic pin stays authorized after new revision")

# Effective permissions & provenance
eff = reg.effective_permissions_for(conn_res.id, target_user_id: member.id)
assert!(eff[:effective_permissions].sort == %w[use view], "member has view+use")
assert!(eff[:provenance]["use"] == ["direct"], "provenance reports direct")

# Revoke use -> authorize_pinned! returns false
conn_res.reload
reg.batch_change_grants!(conn_res.id, generation: conn_res.generation, ops: [
  { "action" => "revoke", "permission" => "use", "user_id" => member.id }
])
authz_denied = Core::ExecutionGrant.authorize_pinned!(
  subject_issuer: "https://auth.example.test/realms/booeluo",
  subject_id: "sub-#{member.id}",
  revision_ids: [conn_rev.id],
  job_id: "job-historic-1"
)
assert!(authz_denied[:authorized] == false && authz_denied[:reason] == "permission_revoked",
  "revoked use denies pinned execution")

# Group grant union keeps authorization valid after direct revoke
grp = Core::Group.create!(name: "grp-#{SecureRandom.hex(3)}")
Core::Membership.create!(group_id: grp.id, user_id: member.id)
conn_res.reload
reg.batch_change_grants!(conn_res.id, generation: conn_res.generation, ops: [
  { "action" => "grant", "permission" => "use", "group_id" => grp.id }
])
authz_grp = Core::ExecutionGrant.authorize_pinned!(
  subject_issuer: "https://auth.example.test/realms/booeluo",
  subject_id: "sub-#{member.id}",
  revision_ids: [conn_rev.id],
  job_id: "job-historic-1"
)
assert!(authz_grp[:authorized] == true, "group grant restores authorization")

# Archive denies pinned execution
conn_res.reload
reg.archive!(conn_res.id, generation: conn_res.generation)
authz_arch = Core::ExecutionGrant.authorize_pinned!(
  subject_issuer: "https://auth.example.test/realms/booeluo",
  subject_id: "sub-#{member.id}",
  revision_ids: [conn_rev.id],
  job_id: "job-historic-1"
)
assert!(authz_arch[:authorized] == false, "archived resource denies execution")

puts "app_plane acceptance: OK"
