module Core
  class IngestionController < ApplicationController
    TYPES = { "jpg" => "image/jpeg", "png" => "image/png", "webp" => "image/webp", "gif" => "image/gif" }.freeze

    # Fallback for native Local2 URLs. Legacy static files remain on their
    # read-only mount. Worker outages never block reading committed media.
    def show
      response.headers["Cache-Control"] = "private, no-store"
      path = request.path_parameters
      digest = path.fetch(:digest)
      return head :not_found unless digest.start_with?(path.fetch(:a) + path.fetch(:b))

      post = Post.find_by(md5: digest)
      return head :not_found unless post&.can_be_seen_by?(@current_user)
      if (post.is_pending? || post.is_held?) && post.user_id != @current_user.id && !@current_user.is_janitor_or_higher?
        return head :not_found
      end

      preview = path[:variant] == "preview"
      ext = preview ? "jpg" : post.file_ext
      return head :not_found unless TYPES.key?(ext) && path[:format] == ext

      operation = Ingestion.find_by(post_id: post.id, file_ext: post.file_ext)
      return head :not_found unless operation
      bytes, expected = preview ? [operation.preview, operation.preview_sha256] : [operation.original, operation.sha256]
      return head :service_unavailable unless Digest::SHA256.hexdigest(bytes) == expected

      response.headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
      response.headers["X-Content-Type-Options"] = "nosniff"
      send_data bytes, disposition: "inline", type: TYPES.fetch(ext), filename: "#{digest}.#{ext}"
    end
  end
end
