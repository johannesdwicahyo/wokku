require "zlib"

module Api
  module V1
    module Agent
      # wokkud errors unit forwards gzip NDJSON batches: {app_id, received_at, event}.
      class ErrorEventsController < BaseController
        MAX_BYTES = 32 * 1024 * 1024

        def create
          raw = Zlib::GzipReader.new(StringIO.new(request.body.read)).read(MAX_BYTES + 1)
          return head :bad_request if raw.bytesize > MAX_BYTES

          mine = @server.app_records.pluck(:id).to_set
          bad = 0
          lines = raw.each_line.filter_map do |l|
            JSON.parse(l, max_nesting: false) if l.present?
          rescue JSON::ParserError
            bad += 1
            nil
          end
          Rails.logger.warn("errors events: skipped #{bad} unparseable line(s) from server #{@server.id}") if bad.positive?
          lines = lines.select { |l| l.is_a?(Hash) && mine.include?(l["app_id"]) }
          ::Errors::Ingest.call(server: @server, lines: lines)
          head :accepted
        rescue Zlib::Error
          head :bad_request
        end
      end
    end
  end
end
