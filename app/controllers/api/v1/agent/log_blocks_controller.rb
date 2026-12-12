module Api
  module V1
    module Agent
      # wokkud logs unit uploads one gzip NDJSON block. 4xx is permanent for
      # the uploader (it quarantines), so only genuinely bad requests get one.
      class LogBlocksController < BaseController
        def create
          return head :content_too_large if request.content_length.to_i > ::Logs::Store::MAX_BYTES

          h = request.headers
          start_ms, end_ms = Integer(h["X-Wokku-Start"], 10), Integer(h["X-Wokku-End"], 10)
          lines, errors = Integer(h["X-Wokku-Lines"], 10), Integer(h["X-Wokku-Errors"], 10)
          sha = h["X-Wokku-Sha256"].to_s
          return head :unprocessable_content unless sha.match?(/\A\h{64}\z/) && h["X-Wokku-App"].present? &&
                                                   end_ms >= start_ms && lines >= 0 && errors >= 0

          status, _block = ::Logs::Store.ingest!(
            server: @server, app_name: h["X-Wokku-App"],
            started_at: Time.at(start_ms / 1000, start_ms % 1000, :millisecond).utc,
            ended_at: Time.at(end_ms / 1000, end_ms % 1000, :millisecond).utc,
            line_count: lines, error_count: errors, sha256: sha.downcase, io: request.body
          )
          head({ created: :created, duplicate: :ok, unknown_app: :accepted }.fetch(status))
        rescue ArgumentError, TypeError, ::Logs::Store::ShaMismatch
          head :unprocessable_content
        rescue ::Logs::Store::TooLarge
          head :content_too_large
        end
      end
    end
  end
end
