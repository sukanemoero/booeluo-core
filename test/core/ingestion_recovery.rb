# Used only after the disposable live-ingestion fixture has committed a post.
require "rack/mock"

abort "Disposable Core database required" unless ApplicationRecord.connection_db_config.database == "core_acceptance"
expected_available = ARGV.fetch(0) == "online"
abort "Unexpected ingestion capability" unless Core::IngestionGate.available? == expected_available

operation = Core::Ingestion.joins(:post).find_by!(user_id: User.find_by!(name: "live_fixture").id)
response = Rack::MockRequest.new(Rails.application).get("https://core.invalid#{operation.post.file_url}",
  "REMOTE_ADDR" => "192.0.2.42")
unless response.status == 200 && Digest::SHA256.hexdigest(response.body) == operation.sha256
  abort "Worker availability affected retrieval of the durable original"
end

puts "With workers #{expected_available ? 'restored' : 'offline'}: expected readiness and original retrieval verified."
