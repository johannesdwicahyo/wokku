module Api
  module V1
    class LogDrainsController < BaseController
      before_action :set_app_record

      def index
        authorize LogDrain.new(app_record: @app_record), :index?
        render json: @app_record.log_drains.order(:created_at, :id).map { |d| payload(d) }
      end

      def create
        drain = @app_record.log_drains.build(params.permit(:url, :token, :kind))
        authorize drain

        if drain.save
          track("log_drain.added", target: @app_record, metadata: { kind: drain.kind })
          render json: payload(drain), status: :created
        else
          render_api_error(:validation_failed, message: drain.errors.full_messages.to_sentence, details: drain.errors.full_messages)
        end
      end

      def destroy
        drain = @app_record.log_drains.find(params[:id])
        authorize drain
        drain.destroy!
        track("log_drain.removed", target: @app_record, metadata: { kind: drain.kind })
        render json: { message: "Log drain removed" }
      end

      private

      def set_app_record
        @app_record = policy_scope(AppRecord).lookup!(params[:app_id])
      end

      # The token is write-only: never serialised. The URL is the display form
      # (query masked): viewers can list drains, and webhook URLs carry secrets.
      def payload(drain)
        drain.slice(:id, :kind, :enabled, :last_error, :last_success_at).merge("url" => drain.display_url)
      end
    end
  end
end
