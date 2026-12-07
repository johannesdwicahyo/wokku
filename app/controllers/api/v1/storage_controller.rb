module Api
  module V1
    # App data folders: named Docker volumes (wokku-<app>-<slug>) mounted by
    # wokkud. Changes take effect on the next converge (ApplyResourcesJob).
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
        path = params[:path].to_s.strip
        return render_api_error(:storage_path_invalid, message: "path is required") if path.blank?

        normalized = AppRecord.normalize_storage_path(path)
        workdir = image_workdir
        if workdir && (reason = ::Apps::StoragePaths.error_for(@app_record, normalized, workdir: workdir, custom: true))
          raise ::Apps::StoragePaths::Invalid, reason
        end
        @app_record.add_storage_folder!(normalized, source: "custom")
        track("storage.added", target: @app_record, metadata: { path: normalized })
        ApplyResourcesJob.perform_later(@app_record.id)
        render json: { folder: @app_record.storage_folders.find { |f| f[:path] == normalized },
                       message: "Added. The app restarts to mount it." }, status: :created
      rescue ::Apps::StoragePaths::Invalid => e
        render_api_error(:storage_path_invalid, message: e.message)
      end

      def destroy
        path = params[:path].to_s.strip
        return render_api_error(:storage_path_invalid, message: "path is required") if path.blank?

        @app_record.remove_storage_folder!(path)
        track("storage.removed", target: @app_record, metadata: { path: path })
        ApplyResourcesJob.perform_later(@app_record.id)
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

      # Best-effort: the image's WORKDIR is an extra reserved path. Any failure
      # (no deploy yet, host unreachable) means no workdir; the add still validates.
      def image_workdir
        deploy = @app_record.deploys.where(status: :succeeded).order(created_at: :desc).first
        ref = deploy&.wokkud_image_ref if deploy&.builder == "wokkud"
        ref ||= ::Lifecycle::Ops.image_ref_from(
          @app_record.lifecycle_ops.succeeded.where(kind: "stack.converge").order(:created_at).last&.params
        )
        return nil if ref.blank?
        ::Apps::Volumes.image_config(@app_record.server, ref, pull: false)[:workdir]
      rescue StandardError
        nil
      end
    end
  end
end
