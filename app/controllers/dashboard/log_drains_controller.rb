module Dashboard
  class LogDrainsController < BaseController
    before_action :set_app

    def create
      drain = @app.log_drains.build(drain_params)
      authorize drain

      if drain.save
        track("log_drain.added", target: @app, metadata: { app: @app.name, kind: drain.kind })
        redirect_to dashboard_app_logs_path(@app), notice: t("logs.drains.added")
      else
        redirect_to dashboard_app_logs_path(@app), alert: drain.errors.full_messages.to_sentence
      end
    end

    def destroy
      drain = @app.log_drains.find(params[:id])
      authorize drain
      drain.destroy!
      track("log_drain.removed", target: @app, metadata: { app: @app.name, kind: drain.kind })
      redirect_to dashboard_app_logs_path(@app), notice: t("logs.drains.removed")
    end

    private

    def set_app
      @app = AppRecord.find(params[:app_id])
    end

    def drain_params
      params.require(:log_drain).permit(:url, :token, :kind)
    end
  end
end
