module Api
  module V1
    module Agent
      # wokkud logs unit uploads one gzip NDJSON block. 4xx is permanent for
      # the uploader (it quarantines), so only genuinely bad requests get one.
      class LogBlocksController < BaseController
        def create
          return head :content_too_large if request.content_length.to_i > ::Logs::Store::MAX_BYTES

          h = request.headers
          start_ms, end_ms, lines, errors = parse_numbers(h)
          sha = h["X-Wokku-Sha256"].to_s
          return head :unprocessable_content unless start_ms && sha.match?(/\A\h{64}\z/) && h["X-Wokku-App"].present?

          status, _block = ::Logs::Store.ingest!(
            server: @server, app_name: h["X-Wokku-App"],
            started_at: Time.at(start_ms / 1000, start_ms % 1000, :millisecond).utc,
            ended_at: Time.at(end_ms / 1000, end_ms % 1000, :millisecond).utc,
            line_count: lines, error_count: errors, sha256: sha.downcase, io: request.body
          )
          head({ created: :created, duplicate: :ok, unknown_app: :accepted }.fetch(status))
        rescue ::Logs::Store::ShaMismatch
          head :unprocessable_content
        rescue ::Logs::Store::TooLarge
          head :content_too_large
        end

        private

        MAX_INT = 2**31 - 1
        DAY_MS = 86_400_000

        # [start_ms, end_ms, lines, errors], or nil when any header is malformed or out of range.
        def parse_numbers(h)
          start_ms, end_ms, lines, errors = %w[Start End Lines Errors].map { |k| Integer(h["X-Wokku-#{k}"], 10) }
          now_ms = (Time.now.to_f * 1000).to_i
          ok = start_ms >= 0 && end_ms >= start_ms && end_ms - start_ms <= DAY_MS && start_ms <= now_ms + DAY_MS &&
               lines.between?(0, MAX_INT) && errors.between?(0, MAX_INT)
          [ start_ms, end_ms, lines, errors ] if ok
        rescue ArgumentError, TypeError
          nil
        end
      end
    end
  end
end
