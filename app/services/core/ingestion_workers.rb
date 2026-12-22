require "base64"
require "digest"
require "json"
require "openssl"
require "securerandom"
require "socket"
require "timeout"

module Core
  # One mutually authenticated, length-framed request per Unix connection.
  # No host lookup, proxy, redirect, user-supplied path, filename or URL.
  class IngestionWorkers
    class Rejected < StandardError; end
    Unavailable = IngestionGate::Unavailable
    DEFAULT_MAX_BYTES = 16_777_216
    MIN_MAX_BYTES = 1_048_576
    MAX_MAX_BYTES = 67_108_864
    MAX_BYTES = DEFAULT_MAX_BYTES
    MAX_PREVIEW = 262_144
    MAX_AGE = 30
    SOCKETS = { "scan" => "/run/core/scan/worker.sock", "decode" => "/run/core/decode/worker.sock" }.freeze
    CERT = "/run/core/ingestion_cert"
    KEY = "/run/core/ingestion_key"
    CA = "/run/core/ingestion_ca"

    def self.max_bytes
      raw = ENV["CORE_MAX_UPLOAD_BYTES"]
      return DEFAULT_MAX_BYTES if raw.nil? || raw.empty?

      val = Integer(raw, 10)
      return DEFAULT_MAX_BYTES unless val.between?(MIN_MAX_BYTES, MAX_MAX_BYTES)

      val
    rescue ArgumentError, TypeError
      DEFAULT_MAX_BYTES
    end

    def self.configured?
      [CERT, KEY, CA].all? { |path| File.file?(path) && File.readable?(path) } &&
        SOCKETS.values.all? { |path| File.socket?(path) }
    end

    def self.ready?
      configured?
    end

    def self.format_of(bytes)
      return "jpg" if bytes.start_with?("\xff\xd8\xff".b)
      return "png" if bytes.start_with?("\x89PNG\r\n\x1a\n".b)
      return "gif" if bytes.start_with?("GIF87a", "GIF89a")
      return "webp" if bytes.start_with?("RIFF") && bytes.byteslice(8, 4) == "WEBP"

      raise Rejected
    end

    def verify!(operation)
      bytes = operation.original.b.freeze
      raise Unavailable unless bytes.bytesize == operation.byte_count &&
        Digest::SHA256.hexdigest(bytes) == operation.sha256 && self.class.format_of(bytes) == operation.file_ext

      scan = request("scan", operation.id, bytes)
      result = request("decode", operation.id, bytes)
      width, height = result.values_at("width", "height")
      raise Unavailable unless [width, height].all? { |n| n.is_a?(Integer) && n.between?(1, 8192) } &&
        width * height <= 16_000_000 && result["frames"].eql?(1) && result["preview"].is_a?(String)

      preview = Base64.strict_decode64(result["preview"]).freeze
      raise Unavailable unless preview.bytesize.between?(1, MAX_PREVIEW) && preview.start_with?("\xff\xd8\xff".b) &&
        preview.end_with?("\xff\xd9".b) && Digest::SHA256.hexdigest(preview) == result["preview_sha256"]
      preview_scan = request("scan", operation.id, preview)
      { width: width, height: height, preview: preview, preview_sha256: result["preview_sha256"],
        verified_at: Time.at([scan, result, preview_scan].map { |reply| reply.fetch("at") }.min).utc }
    rescue ArgumentError
      raise Unavailable
    end

    private

    def request(role, id, bytes)
      binding = { "role" => role, "id" => id, "nonce" => SecureRandom.hex(16),
        "sha256" => Digest::SHA256.hexdigest(bytes), "size" => bytes.bytesize,
        "format" => self.class.format_of(bytes) }
      header = JSON.generate(binding)
      reply = exchange(role, [header.bytesize].pack("N") + header + bytes)
      raise Unavailable unless reply.is_a?(Hash) && binding.all? { |key, value| reply[key].eql?(value) } &&
        reply["at"].is_a?(Integer) && (Time.now.to_i - reply["at"]).between?(0, MAX_AGE)
      raise Rejected if reply["status"] == "rejected"
      raise Unavailable unless reply["status"] == "ok"

      reply
    end

    def exchange(role, payload)
      context = OpenSSL::SSL::SSLContext.new
      context.min_version = OpenSSL::SSL::TLS1_3_VERSION
      context.cert = OpenSSL::X509::Certificate.new(File.binread(CERT))
      context.key = OpenSSL::PKey.read(File.binread(KEY), "")
      context.ca_file = CA
      context.verify_mode = OpenSSL::SSL::VERIFY_PEER
      context.verify_hostname = true
      Timeout.timeout(15) do
        UNIXSocket.open(SOCKETS.fetch(role)) do |socket|
          tls = OpenSSL::SSL::SSLSocket.new(socket, context)
          tls.hostname = "#{role}.core.internal"
          tls.connect
          tls.post_connection_check(tls.hostname)
          tls.write(payload)
          length = tls.read(4)
          raise Unavailable unless length&.bytesize == 4
          size = length.unpack1("N")
          raise Unavailable unless size.between?(1, role == "scan" ? 1024 : 352_000)
          body = tls.read(size)
          raise Unavailable unless body&.bytesize == size

          JSON.parse(body, max_nesting: 2, allow_duplicate_key: false)
        ensure
          tls&.close
        end
      end
    rescue SystemCallError, IOError, OpenSSL::OpenSSLError, Timeout::Error, JSON::ParserError, ArgumentError
      raise Unavailable
    end
  end
end
