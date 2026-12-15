module Dashboard
  # Per-app wokkud errors settings: email toggle, key rotation, drop a custom SENTRY_DSN.
  class ErrorSettingsController < BaseController
    before_action :set_app
    before_action { authorize @app, :update? }

    def update
      @app.update!(errors_email_enabled: ActiveModel::Type::Boolean.new.cast(params[:errors_email_enabled]))
      back t("error_issues.settings.email_saved")
    end

    def rotate_key
      @app.rotate_errors_key!
      back t("error_issues.settings.rotated")
    end

    def custom_dsn
      @app.env_vars.where(key: "SENTRY_DSN").destroy_all
      back t("error_issues.settings.use_wokku_done")
    end

    private

    def set_app
      @app = AppRecord.find(params[:app_id])
    end

    def back(notice)
      redirect_to dashboard_app_error_issues_path(@app), notice: notice
    end
  end
end
