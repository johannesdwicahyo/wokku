module Dashboard
  module Apps
    # Per-app health check setting: auto, a path, or off. Applies on the next deploy or restart.
    class HealthChecksController < BaseController
      def update
        app = AppRecord.lookup!(params[:app_id])
        authorize app, :update?
        mode = params.require(:health_check_mode)
        app.assign_health_check(mode: mode, path: (params[:health_check_path] if mode == "path"))
        if app.save
          flash[:health_check_saved] = true
          redirect_to dashboard_app_releases_path(app, anchor: "health-check"),
                      notice: "Health check saved. It takes effect on the next deploy or restart."
        else
          redirect_to dashboard_app_releases_path(app, anchor: "health-check"),
                      alert: "Health check not saved: #{app.errors.full_messages.to_sentence}"
        end
      end
    end
  end
end
