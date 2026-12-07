# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dashboard::StorageFolders", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:app_record) { app_records(:two) }
  let(:base) { "/dashboard/apps/#{app_record.id}/storage_folders" }

  before do
    # Never pull an image inside a request; no deploy => no workdir lookup anyway.
    allow(Apps::Volumes).to receive(:image_config).and_return({ workdir: "/app" })
    allow(ApplyResourcesJob).to receive(:perform_later)
  end

  context "as a member" do
    before { sign_in users(:two) }

    it "adds a custom folder, restarts the app and redirects with a notice" do
      post base, params: { path: "/data" }
      expect(response).to redirect_to(dashboard_app_resources_path(app_record))
      expect(flash[:notice]).to eq("Added. The app restarts to mount it.")
      expect(app_record.reload.storage_mounts).to include("/data")
      expect(ApplyResourcesJob).to have_received(:perform_later).with(app_record.id)
    end

    it "redirects with the Invalid message for a bad path" do
      post base, params: { path: "relative" }
      expect(response).to redirect_to(dashboard_app_resources_path(app_record))
      expect(flash[:alert]).to be_present
      expect(app_record.reload.storage_mounts).not_to include("relative")
    end

    it "detaches a folder into storage_mounts_ignored" do
      app_record.add_storage_folder!("/data", source: "custom")
      delete "#{base}/folder", params: { path: "/data" }
      expect(response).to redirect_to(dashboard_app_resources_path(app_record))
      expect(flash[:notice]).to eq("Detached. The data is kept until the app is deleted.")
      app_record.reload
      expect(app_record.storage_mounts).not_to include("/data")
      expect(app_record.storage_mounts_ignored).to include("/data")
    end

    it "alerts when detaching something that is not a data folder" do
      delete "#{base}/folder", params: { path: "/nope" }
      expect(flash[:alert]).to eq("not a data folder")
    end
  end

  it "refuses a viewer" do
    viewer = User.create!(email: "viewer-folders@example.com", password: "password123456")
    TeamMembership.create!(user: viewer, team: app_record.team, role: :viewer)
    sign_in viewer
    post base, params: { path: "/data" }
    expect(app_record.reload.storage_mounts).not_to include("/data")
    expect(response).not_to redirect_to(dashboard_app_resources_path(app_record))
  end

  describe "Resources page" do
    before do
      sign_in users(:two)
      allow(Wokku.config).to receive(:resource_builder?).and_return(true)
      allow_any_instance_of(Dashboard::ResourcesController).to receive(:sync_process_scales_safely)
    end

    it "lists folders and shows the volume slider for a detected folder alone" do
      app_record.update!(storage_mounts: [])
      app_record.add_storage_folder!("/var/lib/thing", source: "detected")
      get dashboard_app_resources_path(app_record, deferred: 1)
      expect(response.body).to include("Data folders").and include("/var/lib/thing").and include("detected")
      expect(response.body).to include("Volume disk")
      expect(response.body).to include("Detach this folder?")
    end
  end
end
