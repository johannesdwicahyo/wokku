module Api
  module V1
    module Agent
      # accepted counts feed the monthly cap; "_host" drops stay in errors_status only.
      class ErrorStatusesController < BaseController
        def create
          payload = params.permit(accepted: {}, dropped: {}).to_h
          @server.update_columns(errors_status: payload, errors_status_at: Time.current)
          month = Time.now.utc.strftime("%Y-%m")
          payload["accepted"].to_h.each do |app_id, n|
            n = n.to_i
            next unless n.positive?

            # Atomic: a stale month resets to n, otherwise adds n.
            @server.app_records.where(id: app_id).update_all([
              "errors_monthly_count = CASE WHEN errors_month IS NOT DISTINCT FROM ? THEN errors_monthly_count + ? ELSE ? END, errors_month = ?",
              month, n, n, month
            ])
          end
          head :no_content
        end
      end
    end
  end
end
