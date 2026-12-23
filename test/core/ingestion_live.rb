# End-to-end, disposable PostgreSQL with real TLS workers. No stubs.
require "rack/mock"
require "rack/test"
require "stringio"

abort "Disposable Core database required" unless ApplicationRecord.connection_db_config.database == "core_acceptance"
abort "Isolated ingestion workers are unavailable" unless Core::IngestionGate.available?

original = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAABQAAAAeCAIAAACjcKk8AAAAIklEQVR4nGP8//8/A7mAiWydo5pHNY9qHtU8qnlU8xDQDAA1eAM5pHzkHQAAAABJRU5ErkJggg==")
db = ApplicationRecord.connection
id = db.select_value("INSERT INTO users (name, name_normalized, password_hash, level)
  VALUES ('live_fixture', 'live_fixture', '!', 30) RETURNING id")
user = User.find(id)
Core::Account.create!(user_id: id, state: "active")
token = Core::Session.issue!(user)
Thread.current["danbooru-user"] = user
Thread.current["danbooru-user_id"] = id
Thread.current["danbooru-ip_addr"] = "192.0.2.42"
ActiveRecord::Base.init_history
publisher = Core::IngestionPublication.new(user: user, token: token, ip: "192.0.2.42")
upload = ->(bytes, key) do
  file = ActionDispatch::Http::UploadedFile.new(tempfile: StringIO.new(bytes), filename: "synthetic.png")
  publisher.call(file: file, tags: "live_fixture", rating: "s", key: key)
end

issuer = "https://fixture-security.invalid"
ENV.update({
  "ISSUER" => issuer, "AUTHORIZATION_URL" => "#{issuer}/authorize", "TOKEN_URL" => "#{issuer}/token",
  "JWKS_URL" => "#{issuer}/jwks", "CLIENT_ID" => "browser-fixture",
  "REDIRECT_URI" => "https://core.invalid/core/auth/callback"
}.transform_keys { |name| "CORE_OIDC_#{name}" })
Core::Identity.create!(user_id: id, issuer: issuer, subject: "live-upload")
key = OpenSSL::PKey::RSA.generate(2048)
jwk = JWT::JWK.new(key.public_key, kid: "synthetic")
orig_request = Core::HttpsJson.method(:request)
id_token = nil
Core::HttpsJson.define_singleton_method(:request) do |uri, _request|
  if uri.path == "/jwks"
    { "keys" => [jwk.export.transform_keys(&:to_s)] }
  else
    { "id_token" => id_token }
  end
end

begin
  browser = Rack::Test::Session.new(Rack::MockSession.new(Rails.application))
  origin = "https://core.invalid"
  csrf = lambda do |body|
    Nokogiri::HTML(body).at_css('meta[name="csrf-token"]')["content"]
  end
  login = browser.get("#{origin}/user/login")
  abort "Native login page unavailable" unless login.status == 200
  begin_login = browser.post("#{origin}/core/auth/start", {}, "HTTP_X_CSRF_TOKEN" => csrf.call(login.body))
  abort "Login start failed" unless begin_login.status == 302
  flow = URI.decode_www_form(URI(begin_login["Location"]).query).to_h
  now = Time.now.to_i
  id_token = JWT.encode({ "sub" => "live-upload", "iss" => issuer, "aud" => "browser-fixture",
    "nonce" => flow.fetch("nonce"), "iat" => now, "exp" => now + 45 }, key, "RS256", kid: "synthetic")
  callback = browser.get("#{origin}/core/auth/callback",
    state: flow.fetch("state"), code: "fixture-code", iss: issuer)
  abort "Fixture callback failed" unless callback.status == 302
  form = browser.get("#{origin}/post/upload")
  abort "Authenticated upload form unavailable" unless form.status == 200 &&
    Nokogiri::HTML(form.body).at_css('input[type="file"][name="post[file]"]')
  multipart = Rack::Test::UploadedFile.new(StringIO.new(original), "image/png", original_filename: "fixture.png")
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  uploaded = browser.post("#{origin}/post/create.json",
    { post: { file: multipart, tags: "live_fixture", rating: "s" } },
    "HTTP_X_CSRF_TOKEN" => csrf.call(form.body), "HTTP_IDEMPOTENCY_KEY" => "live")
  abort "Native multipart upload returned #{uploaded.status}" unless uploaded.status == 200
  published = Core::Ingestion.find(JSON.parse(uploaded.body).fetch("operation_id"))
ensure
  Core::HttpsJson.define_singleton_method(:request, orig_request)
end
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
abort "Unexpected publication" unless published.post_id && published.post.width == 20 &&
  published.post.height == 30 && published.original == original && published.preview.present?
abort "Idempotent upload returned a different post" unless upload.call(original, "live").post_id == published.post_id
begin
  upload.call(original.byteslice(0, 32), "truncated")
  abort "Decoder accepted a truncated PNG"
rescue Core::IngestionWorkers::Rejected
  abort "Missing redacted failure count" unless Core::IngestionFailure.exists?(user_id: id, reason: "rejected")
end

published.post.update_columns(status: "active")
browser = Rack::MockRequest.new(Rails.application)
response = browser.get("https://core.invalid#{published.post.file_url}", "REMOTE_ADDR" => "192.0.2.42")
abort "Published bytes did not round-trip" unless response.status == 200 && response.body.b == original
puts format("Live isolated ClamAV and decoder: native post and byte-identical retrieval; malformed file rejected (single sample: %.3fs).", elapsed)
