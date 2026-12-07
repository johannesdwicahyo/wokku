module Dashboard
  # App data folders (named Docker volumes). The path travels in the form
  # body, not the URL, because it contains slashes.
  class StorageFoldersController < BaseController
    before_action :set_app

    def create
      authorize @app, :update?
      path = AppRecord.normalize_storage_path(params[:path])
      raise ::Apps::StoragePaths::Invalid, "path is required" if path.blank?

      workdir = image_workdir
      if workdir && (reason = ::Apps::StoragePaths.error_for(@app, path, workdir: workdir, custom: true))
        raise ::Apps::StoragePaths::Invalid, reason
      end
      @app.add_storage_folder!(path, source: "custom")
      track("storage.added", target: @app, metadata: { path: path })
      ApplyResourcesJob.perform_later(@app.id)
      redirect_to dashboard_app_resources_path(@app), notice: t("resources.data_folders.added")
    rescue ::Apps::StoragePaths::Invalid => e
      redirect_to dashboard_app_resources_path(@app), alert: e.message
    end

    def destroy
      authorize @app, :update?
      path = AppRecord.normalize_storage_path(params[:path])
      @app.remove_storage_folder!(path)
      track("storage.removed", target: @app, metadata: { path: path })
      ApplyResourcesJob.perform_later(@app.id)
      redirect_to dashboard_app_resources_path(@app), notice: t("resources.data_folders.detached")
    rescue ::Apps::StoragePaths::Invalid => e
      redirect_to dashboard_app_resources_path(@app), alert: e.message
    end

    private

    def set_app
      @app = policy_scope(AppRecord).find(params[:app_id])
    end

    # Best-effort, never pulls an image: mirrors Api::V1::StorageController.
    def image_workdir
      deploy = @app.deploys.where(status: :succeeded).order(created_at: :desc).first
      ref = deploy&.wokkud_image_ref if deploy&.builder == "wokkud"
      ref ||= ::Lifecycle::Ops.image_ref_from(
        @app.lifecycle_ops.succeeded.where(kind: "stack.converge").order(:created_at).last&.params
      )
      return nil if ref.blank?
      ::Apps::Volumes.image_config(@app.server, ref, pull: false)[:workdir]
    rescue StandardError
      nil
    end
  end
end
