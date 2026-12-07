# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppRecord, "storage folders" do
  let(:app) { create(:app_record, name: "hermes") }

  it "normalizes and adds once" do
    expect(app.add_storage_folder!("/data/", source: "custom")).to eq "/data"
    app.add_storage_folder!("/data", source: "image")
    expect(app.reload.storage_mounts).to eq [ "/data" ]
    expect(app.storage_folders).to eq [ { path: "/data", source: "custom", volume: "wokku-hermes-data" } ]
  end

  it "raises Invalid with the reason" do
    expect { app.add_storage_folder!("/etc", source: "custom") }.to raise_error(Apps::StoragePaths::Invalid, /./)
  end

  it "defaults legacy sources to template" do
    app.update!(storage_mounts: [ "/opt/data" ])
    expect(app.storage_folders.first[:source]).to eq "template"
  end

  it "removes into ignored and re-adding restores" do
    app.add_storage_folder!("/data", source: "image")
    app.remove_storage_folder!("/data")
    app.reload
    expect(app.storage_mounts).to eq []
    expect(app.storage_mounts_ignored).to eq [ "/data" ]
    expect(app.storage_mount_sources["/data"]).to eq "image"
    expect(app.all_volume_names).to eq [ "wokku-hermes-data" ]
    app.add_storage_folder!("/data", source: "image")
    expect(app.reload.storage_mounts_ignored).to eq []
    expect { app.remove_storage_folder!("/nope") }.to raise_error(Apps::StoragePaths::Invalid, "not a data folder")
  end

  it "keeps mounts_for_converge output" do
    app.update!(storage_mounts: [ "/opt/data" ])
    expect(app.mounts_for_converge).to eq [ { "volume" => "wokku-hermes-opt-data", "path" => "/opt/data" } ]
  end
end
