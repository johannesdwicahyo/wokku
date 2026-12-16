module Dashboard
  module Apps
    # Per-app switch for traffic alert notifications (rows and ranking continue).
    class TrafficSettingsController < BaseController
      def update
        app = AppRecord.lookup!(params[:app_id])
        authorize app, :update?
        on = ActiveModel::Type::Boolean.new.cast(params.require(:traffic_alerts_enabled))
        app.update!(traffic_alerts_enabled: on)
        redirect_to dashboard_app_monitor_path(app), notice: "Traffic alerts turned #{on ? 'on' : 'off'}."
      end
    end
  end
end
