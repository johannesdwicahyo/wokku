module Dashboard
  # App data folders (named Docker volumes). The path travels in the form
  # body, not the URL, because it contains slashes.
  class StorageFoldersController < BaseController
    before_action :set_app

    def create
      authorize @app, :update?
      result = ::Apps::StoragePaths.add_custom!(@app, params[:path])
      track("storage.added", target: @app, metadata: { path: AppRecord.normalize_storage_path(params[:path]) })
      notice = t(result == :copying ? "resources.data_folders.copying" : "resources.data_folders.added")
      redirect_to dashboard_app_resources_path(@app), notice: notice
    rescue ::Apps::StoragePaths::Invalid => e
      redirect_to dashboard_app_resources_path(@app), alert: e.message
    end

    def destroy
      authorize @app, :update?
      path = AppRecord.normalize_storage_path(params[:path])
      ::Apps::StoragePaths.remove_custom!(@app, path)
      track("storage.removed", target: @app, metadata: { path: path })
      redirect_to dashboard_app_resources_path(@app), notice: t("resources.data_folders.detached")
    rescue ::Apps::StoragePaths::Invalid => e
      redirect_to dashboard_app_resources_path(@app), alert: e.message
    end

    private

    def set_app
      @app = policy_scope(AppRecord).find(params[:app_id])
    end
  end
end
