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

  before do
    allow(Apps::Volumes).to receive(:image_config).and_return({ volumes: [], workdir: nil })
    allow(Apps::Volumes).to receive(:exists?).and_return(false)
  end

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
        .to have_enqueued_job(ApplyStorageJob).with(app_record.id)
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

    it "refuses the trailing-slash bypass of the code-dir guard (I4)" do
      post api_v1_app_storage_path(app_record), params: { path: "/app////" }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      post api_v1_app_storage_path(app_record), params: { path: "/////" }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(app_record.reload.storage_mounts).to eq([])
    end

    context "when the volume name already exists on the host (I2c)" do
      before { allow(Apps::Volumes).to receive(:exists?).and_return(true) }

      it "refuses, with a short host check" do
        post api_v1_app_storage_path(app_record), params: { path: "/data" }, headers: headers
        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body)["error"]).to match(/already exists on the host/)
        expect(Apps::Volumes).to have_received(:exists?).with(server, "wokku-myapp-data", timeout: 8)
        expect(app_record.reload.storage_mounts).to eq([])
      end

      it "re-attaches the app's own detached folder" do
        app_record.update!(storage_mounts_ignored: [ "/data" ])
        post api_v1_app_storage_path(app_record), params: { path: "/data/" }, headers: headers
        expect(response).to have_http_status(:created)
        expect(app_record.reload.storage_mounts).to eq([ "/data" ])
      end
    end

    it "refuses when the host check itself fails" do
      allow(Apps::Volumes).to receive(:exists?).and_raise(Hosts::Ssh::ConnectionError)
      post api_v1_app_storage_path(app_record), params: { path: "/data" }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["error"]).to eq("Couldn't verify the volume on the host — try again")
    end

    context "when the path is one of the image's VOLUMEs (I5)" do
      before do
        allow(Lifecycle::Ops).to receive(:current_image_ref).and_return("reg/img:1")
        allow(Apps::Volumes).to receive(:image_config).and_return({ volumes: [ "/var/lib/data/" ], workdir: nil })
        app_record.update!(volumes_checked_image: "reg/img:1")
      end

      it "on a running app, re-runs detection (copy, then mount) instead of mounting an empty volume" do
        expect { post api_v1_app_storage_path(app_record), params: { path: "/var/lib/data" }, headers: headers }
          .to have_enqueued_job(ApplyStorageJob).with(app_record.id, detect: true)
        expect(response).to have_http_status(:accepted)
        expect(JSON.parse(response.body)["message"]).to eq(
          "This folder already holds data from the image. Wokku will copy it into a persistent volume and restart the app."
        )
        app_record.reload
        expect(app_record.storage_mounts).to eq([])
        expect(app_record.volumes_checked_image).to be_nil
      end

      it "on a stopped app, refuses" do
        app_record.update!(status: :stopped)
        post api_v1_app_storage_path(app_record), params: { path: "/var/lib/data" }, headers: headers
        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body)["error"]).to eq("Start or deploy the app first so its existing data can be moved into the folder.")
        expect(app_record.reload.volumes_checked_image).to eq("reg/img:1")
      end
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
        .to have_enqueued_job(ApplyStorageJob).with(app_record.id)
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
