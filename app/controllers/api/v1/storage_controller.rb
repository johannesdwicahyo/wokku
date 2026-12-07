module Api
  module V1
    # App data folders: named Docker volumes (wokku-<app>-<slug>) mounted by
    # wokkud. Changes take effect on the next converge (ApplyStorageJob).
    class StorageController < BaseController
      before_action :set_app_record
      before_action :authorize_app

      def show
        render json: {
          folders: @app_record.storage_folders,
          ignored: Array(@app_record.storage_mounts_ignored),
          volume_disk_gb: @app_record.volume_disk_gb,
          volume_used_gb: @app_record.volume_used_gb
        }
      end

      def create
        result = ::Apps::StoragePaths.add_custom!(@app_record, params[:path])
        normalized = AppRecord.normalize_storage_path(params[:path])
        track("storage.added", target: @app_record, metadata: { path: normalized })
        if result == :copying
          render json: { message: ::Apps::StoragePaths::COPY_NOTICE }, status: :accepted
        else
          render json: { folder: @app_record.storage_folders.find { |f| f[:path] == normalized },
                         message: "Added. The app restarts to mount it." }, status: :created
        end
      rescue ::Apps::StoragePaths::Invalid => e
        render_api_error(:storage_path_invalid, message: e.message)
      end

      def destroy
        path = params[:path].to_s.strip
        return render_api_error(:storage_path_invalid, message: "path is required") if path.blank?

        ::Apps::StoragePaths.remove_custom!(@app_record, path)
        track("storage.removed", target: @app_record, metadata: { path: path })
        render json: { message: "Detached. The data is kept until the app is deleted." }
      rescue ::Apps::StoragePaths::Invalid => e
        render_api_error(:storage_path_invalid, message: e.message)
      end

      private

      def set_app_record
        @app_record = policy_scope(AppRecord).lookup!(params[:app_id])
      end

      def authorize_app
        authorize @app_record, action_name == "show" ? :show? : :update?
      end
    end
  end
end
