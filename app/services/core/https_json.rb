require "net/http"
require "uri"

module Core
  class HttpsJson
    class Error < StandardError; end

    def self.url(value)
      uri = URI.parse(value.to_s)
      unless uri.is_a?(URI::HTTPS) && uri.host.present? && !uri.userinfo && !uri.query && !uri.fragment
        raise Error, "invalid HTTPS endpoint"
      end
      uri
    rescue URI::InvalidURIError
      raise Error, "invalid HTTPS endpoint"
    end

    def self.request(uri, request)
      http = Net::HTTP.new(uri.host, uri.port, nil)
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.min_version = OpenSSL::SSL::TLS1_2_VERSION
      http.open_timeout = 2
      http.read_timeout = 2
      http.write_timeout = 2
      http.max_retries = 0
      body = +""
      Timeout.timeout(5) do
        http.request(request) do |response|
          raise Error, "unexpected HTTPS response" unless response.is_a?(Net::HTTPOK)
          response.read_body do |chunk|
            body << chunk
            raise Error, "response too large" if body.bytesize > 64.kilobytes
          end
        end
      end
      result = JSON.parse(body)
      raise Error, "expected JSON object" unless result.is_a?(Hash)

      result
    rescue SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError,
      Net::ProtocolError, JSON::ParserError
      raise Error, "HTTPS dependency unavailable"
    end
  end
end
