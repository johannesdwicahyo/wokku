# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API::V1::StorageController", type: :request do
  let(:user) { User.create!(email: "test@example.com", password: "password123456") }
  let(:team) do
    t = Team.create!(name: "Test Team", owner: user)
    TeamMembership.create!(user: user, team: t, role: :admin)
    t
  end
  let(:server) { Server.create!(name: "prod", host: "1.2.3.4", team: team) }
  let!(:app_record) { AppRecord.create!(name: "myapp", server: server, team: team, creator: user) }
  let(:headers) { { "Authorization" => "Bearer #{api_v1_token_for(user)}" } }
  let(:viewer_headers) do
    v = User.create!(email: "viewer@example.com", password: "password123456")
    TeamMembership.create!(user: v, team: team, role: :viewer)
    { "Authorization" => "Bearer #{api_v1_token_for(v)}" }
  end

  before { allow(Apps::Volumes).to receive(:image_config).and_return({ volumes: [], workdir: nil }) }

  it "returns 401 without token" do
    get api_v1_app_storage_path(app_record)
    expect(response).to have_http_status(:unauthorized)
  end

  describe "GET" do
    it "lists folders, ignored paths and disk figures" do
      app_record.add_storage_folder!("/data", source: "custom")
      get api_v1_app_storage_path(app_record), headers: viewer_headers
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["folders"]).to eq([ { "path" => "/data", "source" => "custom", "volume" => "wokku-myapp-data" } ])
      expect(body.keys).to include("ignored", "volume_disk_gb", "volume_used_gb")
    end
  end

  describe "POST" do
    it "adds a folder, enqueues converge and tracks it" do
      expect { post api_v1_app_storage_path(app_record), params: { path: "/data" }, headers: headers }
        .to have_enqueued_job(ApplyResourcesJob).with(app_record.id)
      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body["folder"]["path"]).to eq("/data")
      expect(body["message"]).to eq("Added. The app restarts to mount it.")
      expect(app_record.reload.storage_mounts).to include("/data")
      expect(Activity.where(action: "storage.added").count).to eq(1)
    end

    it "still validates when the image lookup fails" do
      allow(Apps::Volumes).to receive(:image_config).and_raise(Hosts::Ssh::ConnectionError)
      post api_v1_app_storage_path(app_record), params: { path: "/data" }, headers: headers
      expect(response).to have_http_status(:created)
    end

    it "rejects the image WORKDIR" do
      allow(Lifecycle::Ops).to receive(:image_ref_from).and_return("reg/img:1")
      allow(Apps::Volumes).to receive(:image_config).and_return({ volumes: [], workdir: "/srv/code" })
      post api_v1_app_storage_path(app_record), params: { path: "/srv/code" }, headers: headers
      expect(Apps::Volumes).to have_received(:image_config).with(anything, "reg/img:1", pull: false)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["error_code"]).to eq("storage_path_invalid")
    end

    it "rejects a viewer" do
      post api_v1_app_storage_path(app_record), params: { path: "/data" }, headers: viewer_headers
      expect(response).to have_http_status(:forbidden)
      expect(JSON.parse(response.body)["error_code"]).to eq("not_authorized")
    end

    it "rejects a system path" do
      post api_v1_app_storage_path(app_record), params: { path: "/etc" }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["error_code"]).to eq("storage_path_invalid")
    end

    it "requires a path" do
      post api_v1_app_storage_path(app_record), params: { path: " " }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      body = JSON.parse(response.body)
      expect(body["error_code"]).to eq("storage_path_invalid")
      expect(body["error"]).to eq("path is required")
    end
  end

  describe "DELETE" do
    it "detaches a folder into ignored" do
      app_record.add_storage_folder!("/data", source: "detected")
      expect { delete api_v1_app_storage_path(app_record), params: { path: "/data" }, headers: headers }
        .to have_enqueued_job(ApplyResourcesJob)
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["message"]).to eq("Detached. The data is kept until the app is deleted.")
      expect(app_record.reload.storage_mounts_ignored).to include("/data")
      get api_v1_app_storage_path(app_record), headers: headers
      expect(JSON.parse(response.body)["ignored"]).to include("/data")
      expect(Activity.where(action: "storage.removed").count).to eq(1)
    end

    it "422s for an absent path" do
      delete api_v1_app_storage_path(app_record), params: { path: "/nope" }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["error_code"]).to eq("storage_path_invalid")
    end

    it "rejects a viewer" do
      delete api_v1_app_storage_path(app_record), params: { path: "/data" }, headers: viewer_headers
      expect(response).to have_http_status(:forbidden)
    end
  end
end
