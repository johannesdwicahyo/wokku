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
          lines = begin
            raw.each_line.filter_map { |l| JSON.parse(l) if l.present? }
          rescue JSON::ParserError
            return head :bad_request
          end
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
