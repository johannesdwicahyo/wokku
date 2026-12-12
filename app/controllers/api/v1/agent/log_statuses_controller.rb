module Api
  module V1
    module Agent
      # disk_bytes / pruned_unuploaded are gauges re-sent every 60 s: stored, never summed.
      class LogStatusesController < BaseController
        ZERO_TIME = /\A0001-01-01/

        def create
          payload = params.permit(:disk_bytes, :pruned_unuploaded, dropped: {}, drains: [ :id, :last_error, :last_success_at, :dropped ])
          @server.update_columns(logs_status: payload.to_h.except("drains").merge("drains" => payload[:drains].to_a.map { |d| d.to_h.merge("last_error" => d[:last_error]&.slice(0, 1000)) }),
                                 logs_status_at: Time.current)
          mine = LogDrain.where(app_record_id: @server.app_records.select(:id))
          payload[:drains].to_a.each do |d|
            drain = mine.find_by(id: d[:id]) if d[:id].to_s.match?(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)
            next unless drain

            ts = d[:last_success_at].to_s
            drain.update_columns(last_error: d[:last_error].presence&.slice(0, 1000),
                                 last_success_at: ts.blank? || ts.match?(ZERO_TIME) ? nil : (Time.zone.parse(ts) rescue nil))
          end
          head :no_content
        end
      end
    end
  end
end
