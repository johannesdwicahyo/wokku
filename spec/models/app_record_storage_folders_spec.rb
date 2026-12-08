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

  describe "normalize_storage_path (I4)" do
    it "strips every trailing slash and keeps root" do
      expect(described_class.normalize_storage_path("/app////")).to eq "/app"
      expect(described_class.normalize_storage_path("/////")).to eq "/"
      expect(described_class.normalize_storage_path(" /data/ ")).to eq "/data"
      expect(described_class.normalize_storage_path("/data")).to eq "/data"
    end

    it "refuses the bypass paths on add" do
      expect { app.add_storage_folder!("/app////", source: "custom") }.to raise_error(Apps::StoragePaths::Invalid, /hide the app's code/)
      expect { app.add_storage_folder!("/////", source: "custom") }.to raise_error(Apps::StoragePaths::Invalid, /root/)
      expect(app.reload.storage_mounts).to eq []
    end

    it "round-trips add and detach with trailing slashes" do
      app.add_storage_folder!("/data//", source: "custom")
      app.remove_storage_folder!("/data/")
      expect(app.reload.storage_mounts_ignored).to eq [ "/data" ]
    end
  end

  describe "locking (I3)" do
    it "does not lose a concurrent add made through a stale copy" do
      stale = AppRecord.find(app.id)
      app.add_storage_folder!("/a", source: "custom")
      stale.add_storage_folder!("/b", source: "detected")
      expect(app.reload.storage_mounts).to eq [ "/a", "/b" ]
      expect(app.storage_mount_sources).to eq("/a" => "custom", "/b" => "detected")
    end

    it "does not lose a concurrent add when a stale copy detaches" do
      app.add_storage_folder!("/a", source: "custom")
      stale = AppRecord.find(app.id)
      app.add_storage_folder!("/b", source: "custom")
      stale.remove_storage_folder!("/a")
      expect(app.reload.storage_mounts).to eq [ "/b" ]
      expect(app.storage_mounts_ignored).to eq [ "/a" ]
    end
  end

  describe "cross-app volume clash validation (C1)" do
    let!(:other) { create(:app_record, name: "foo-bar", server: app.server, storage_mounts: [ "/data" ]) }

    it "refuses a create whose volume names another app's volume" do
      clash = build(:app_record, name: "foo", server: app.server, storage_mounts: [ "/bar-data" ])
      expect(clash).not_to be_valid
      expect(clash.errors[:storage_mounts]).to include("conflicts with another app's volume")
    end

    it "checks ignored folders and other apps' ignored folders" do
      other.update!(storage_mounts: [], storage_mounts_ignored: [ "/data" ])
      expect(build(:app_record, name: "foo", server: app.server, storage_mounts_ignored: [ "/bar-data" ])).not_to be_valid
    end

    it "refuses a rename into a clash and allows another server" do
      mine = create(:app_record, name: "zzz", server: app.server, storage_mounts: [ "/bar-data" ])
      expect(mine.update(name: "foo")).to be false
      expect(build(:app_record, name: "foo", server: create(:server), storage_mounts: [ "/bar-data" ])).to be_valid
    end

    it "surfaces the clash from add_storage_folder! as Invalid" do
      mine = create(:app_record, name: "foo", server: app.server)
      allow(Apps::StoragePaths).to receive(:error_for).and_return(nil)
      expect { mine.add_storage_folder!("/bar-data", source: "custom") }
        .to raise_error(Apps::StoragePaths::Invalid, "conflicts with another app's volume")
    end
  end

  describe "wokkud infra volume names (Apps::Volumes::INFRA)" do
    it "lists the wokkud-owned volumes" do
      expect(Apps::Volumes::INFRA).to contain_exactly("wokku-buildkit-cache", "wokku-trivy-cache")
    end

    %w[buildkit trivy].each do |name|
      it "refuses an app #{name} with folder /cache (would be wokku-#{name}-cache), whatever the host holds" do
        spoof = build(:app_record, name: name, server: app.server, storage_mounts: [ "/cache" ])
        expect(spoof).not_to be_valid
        expect(spoof.errors[:storage_mounts]).to include("is reserved for a wokku system volume")
      end
    end

    it "refuses it as an ignored folder too" do
      expect(build(:app_record, name: "trivy", server: app.server, storage_mounts_ignored: [ "/cache" ])).not_to be_valid
    end

    it "surfaces it from add_storage_folder! as Invalid" do
      mine = create(:app_record, name: "buildkit", server: app.server)
      allow(Apps::StoragePaths).to receive(:error_for).and_return(nil)
      expect { mine.add_storage_folder!("/cache", source: "custom") }
        .to raise_error(Apps::StoragePaths::Invalid, "is reserved for a wokku system volume")
    end
  end
end
