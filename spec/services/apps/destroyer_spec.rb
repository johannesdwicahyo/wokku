# frozen_string_literal: true

require "rails_helper"

RSpec.describe Apps::Destroyer do
  let(:server) { create(:server) }
  let(:app_record) { create(:app_record, server: server) }

  before do
    allow(Wokku.config.dns_provider).to receive(:delete_app_record)
    allow(Git::BareRepo).to receive(:new).and_return(instance_double(Git::BareRepo, remove!: true))
  end

  describe ".call" do
    it "destroys an exclusively-linked database via DatabaseProvisioner and leaves a shared-linked one alone" do
      other_app = create(:app_record, server: server)
      exclusive_db = create(:database_service, server: server)
      create(:app_database, app_record: app_record, database_service: exclusive_db, alias_name: "POSTGRES")
      shared_db = create(:database_service, server: server, name: "shared-db")
      create(:app_database, app_record: app_record, database_service: shared_db, alias_name: "POSTGRES")
      create(:app_database, app_record: other_app, database_service: shared_db, alias_name: "POSTGRES")

      allow(DatabaseProvisioner).to receive(:destroy!)

      result = described_class.call(app_record)

      expect(DatabaseProvisioner).to have_received(:destroy!).with(database_service: exclusive_db)
      expect(DatabaseProvisioner).not_to have_received(:destroy!).with(database_service: shared_db)
      expect(result.destroyed_db_names).to eq([ exclusive_db.name ])
      expect(DatabaseService.where(id: shared_db.id)).to exist
    end

    it "removes the Swarm stack, then every image of the app, before app.destroy (order pin)" do
      calls = []
      app_record.update!(wokkud_lifecycle: true)
      allow(Lifecycle::Ops).to receive(:remove!) { |app, **| calls << [ :remove!, app.id ] }
      allow(Lifecycle::Ops).to receive(:issue!) { |app, kind, params, **| calls << [ kind, params ] }
      original_destroy = app_record.method(:destroy!)
      allow(app_record).to receive(:destroy!) do
        calls << [ :destroy!, app_record.id ]
        original_destroy.call
      end

      described_class.call(app_record)

      # An empty keep-list deletes every tag from the host registry and the
      # host's local image copies (they leaked GBs per deleted app before).
      expect(calls).to eq([
        [ :remove!, app_record.id ],
        [ "registry.prune", { "repo" => "wokku/#{app_record.name}", "keep_tags" => [] } ],
        [ :destroy!, app_record.id ]
      ])
    end

    it "still destroys the app when the image prune fails, and collects a warning" do
      app_record.update!(wokkud_lifecycle: true)
      allow(Lifecycle::Ops).to receive(:remove!)
      allow(Lifecycle::Ops).to receive(:issue!).and_raise(Lifecycle::Ops::Timeout, "slow")

      result = described_class.call(app_record)

      expect(AppRecord.where(id: app_record.id)).not_to exist
      expect(result.warnings.join).to include("remove images")
    end

    it "refuses while a deploy is in flight and keeps the app (no orphaned services)" do
      create(:deploy, app_record: app_record, status: :building)
      expect { described_class.call(app_record) }.to raise_error(Lifecycle::Ops::Busy)
      expect(AppRecord.where(id: app_record.id)).to exist
    end

    it "does not let a wedged hours-old deploy block deletion" do
      create(:deploy, app_record: app_record, status: :building, created_at: 3.hours.ago)
      expect { described_class.call(app_record) }.to change(AppRecord, :count).by(-1)
    end

    it "keeps the app when stack.remove collides with a live op" do
      app_record.update!(wokkud_lifecycle: true)
      allow(Lifecycle::Ops).to receive(:remove!).and_raise(Lifecycle::Ops::Busy.new(app_record))
      expect { described_class.call(app_record) }.to raise_error(Lifecycle::Ops::Busy)
      expect(AppRecord.where(id: app_record.id)).to exist
    end

    it "with strict_teardown, keeps the app and raises when stack.remove fails, before touching anything else" do
      app_record.update!(wokkud_lifecycle: true)
      allow(Lifecycle::Ops).to receive(:remove!).and_raise(Lifecycle::Ops::Timeout, "slow")
      allow(Lifecycle::Ops).to receive(:issue!)

      expect { described_class.call(app_record, strict_teardown: true) }
        .to raise_error(Apps::Destroyer::TeardownFailed, /#{app_record.name}.*slow/)
      expect(AppRecord.where(id: app_record.id)).to exist
      expect(Lifecycle::Ops).not_to have_received(:issue!)
      expect(Wokku.config.dns_provider).not_to have_received(:delete_app_record)
    end

    it "without strict_teardown, still destroys the app when stack.remove fails, and alerts Sentry about possibly orphaned services" do
      app_record.update!(wokkud_lifecycle: true)
      allow(Lifecycle::Ops).to receive(:remove!).and_raise(Lifecycle::Ops::Failed, "swarm said no")
      allow(Lifecycle::Ops).to receive(:issue!)
      allow(Sentry).to receive(:capture_message)

      result = described_class.call(app_record)

      expect(AppRecord.where(id: app_record.id)).not_to exist
      expect(result.warnings.join).to include("tear down Swarm stack")
      expect(Sentry).to have_received(:capture_message).with(
        /#{app_record.name}.*services may still be running/i, hash_including(level: :error)
      )
    end

    it "still destroys the app when Cloudflare DNS cleanup raises, and collects a warning" do
      allow(Wokku.config.dns_provider).to receive(:delete_app_record).and_raise(Wokku::Providers::DnsError, "boom")

      result = described_class.call(app_record)

      expect(AppRecord.where(id: app_record.id)).not_to exist
      expect(result.warnings.join).to match(/boom/)
    end

    it "processes every DB even when one raises, collects a warning, and the app row is already gone" do
      db_ok = create(:database_service, server: server)
      db_bad = create(:database_service, server: server, name: "bad-db")
      create(:app_database, app_record: app_record, database_service: db_ok, alias_name: "POSTGRES")
      create(:app_database, app_record: app_record, database_service: db_bad, alias_name: "REDIS")

      allow(DatabaseProvisioner).to receive(:destroy!) do |database_service:|
        raise "kaboom" if database_service == db_bad
      end

      result = described_class.call(app_record)

      expect(AppRecord.where(id: app_record.id)).not_to exist
      expect(DatabaseProvisioner).to have_received(:destroy!).with(database_service: db_ok)
      expect(DatabaseProvisioner).to have_received(:destroy!).with(database_service: db_bad)
      expect(result.destroyed_db_names).to eq([ db_ok.name ])
      expect(result.warnings.join).to match(/kaboom/)
    end

    it "still destroys the app when the bare repo removal raises, and collects a warning" do
      allow(Git::BareRepo).to receive(:new).and_return(instance_double(Git::BareRepo).tap { |r|
        allow(r).to receive(:remove!).and_raise("no repo")
      })

      result = described_class.call(app_record)

      expect(AppRecord.where(id: app_record.id)).not_to exist
      expect(result.warnings.join).to match(/no repo/)
    end

    it "returns a Result carrying destroyed_db_names and warnings" do
      result = described_class.call(app_record)

      expect(result.destroyed_db_names).to eq([])
      expect(result.warnings).to eq([])
    end

    it "propagates when app.destroy! fails instead of swallowing it" do
      allow(app_record).to receive(:destroy!).and_raise(ActiveRecord::RecordNotDestroyed.new("nope", app_record))

      expect { described_class.call(app_record) }.to raise_error(ActiveRecord::RecordNotDestroyed)
    end
  end

  describe "data volumes" do
    let(:app_record) { create(:app_record, server: server, name: "foo", storage_mounts: [ "/data" ], storage_mounts_ignored: [ "/old" ]) }
    let(:free_plan) { instance_double(Plan, free?: true) }
    let(:paid_plan) { instance_double(Plan, free?: false) }

    before do
      allow(Apps::Volumes).to receive(:exists?).and_return(true)
      allow(Apps::Volumes).to receive(:remove!)
      allow(Sentry).to receive(:capture_exception)
    end

    it "removes exactly the app's own volume names (never a prefix match like wokku-foo-bar-data)" do
      create(:app_record, server: server, name: "foo-bar", storage_mounts: [ "/data" ])
      allow(app_record).to receive(:owner_plan).and_return(free_plan)

      removed = []
      allow(Apps::Volumes).to receive(:remove!) { |_s, n| removed << n }

      described_class.call(app_record)

      expect(removed).to contain_exactly("wokku-foo-data", "wokku-foo-old")
      expect(Apps::Volumes).not_to have_received(:remove!).with(anything, "wokku-foo-bar-data")
      expect(AppRecord.where(id: app_record.id)).not_to exist
    end

    it "skips volumes that are not on the host" do
      allow(app_record).to receive(:owner_plan).and_return(free_plan)
      allow(Apps::Volumes).to receive(:exists?).with(server, "wokku-foo-old").and_return(false)

      described_class.call(app_record)

      expect(Apps::Volumes).to have_received(:remove!).once.with(server, "wokku-foo-data")
    end

    it "a paid owner: backs up each volume before removing it, while the app row still exists" do
      allow(app_record).to receive(:owner_plan).and_return(paid_plan)
      calls = []
      allow(VolumeBackupService).to receive(:new) do |app, path|
        calls << [ :backup, path, AppRecord.exists?(app.id) ]
        instance_double(VolumeBackupService, perform!: true)
      end
      allow(Apps::Volumes).to receive(:remove!) { |_s, n| calls << [ :remove, n ] }

      described_class.call(app_record)

      expect(calls).to eq([
        [ :backup, "/var/lib/docker/volumes/wokku-foo-data/_data", true ], [ :remove, "wokku-foo-data" ],
        [ :backup, "/var/lib/docker/volumes/wokku-foo-old/_data", true ], [ :remove, "wokku-foo-old" ]
      ])
    end

    it "a failed backup keeps that volume, reports it, and carries on with the next" do
      allow(app_record).to receive(:owner_plan).and_return(paid_plan)
      bad = instance_double(VolumeBackupService)
      allow(bad).to receive(:perform!).and_raise("r2 down")
      allow(VolumeBackupService).to receive(:new).and_return(bad, instance_double(VolumeBackupService, perform!: true))

      result = described_class.call(app_record)

      expect(Apps::Volumes).not_to have_received(:remove!).with(server, "wokku-foo-data")
      expect(Apps::Volumes).to have_received(:remove!).with(server, "wokku-foo-old")
      expect(Sentry).to have_received(:capture_exception).once
      expect(result.warnings.join).to include("wokku-foo-data")
      expect(AppRecord.where(id: app_record.id)).not_to exist
    end

    it "free plans skip the backup" do
      allow(app_record).to receive(:owner_plan).and_return(free_plan)
      allow(VolumeBackupService).to receive(:new)

      described_class.call(app_record)

      expect(VolumeBackupService).not_to have_received(:new)
    end

    it "a failed remove is reported and the loop continues; the app is still deleted" do
      allow(app_record).to receive(:owner_plan).and_return(free_plan)
      allow(Apps::Volumes).to receive(:remove!).with(server, "wokku-foo-data").and_raise(Hosts::Ssh::CommandError, "in use")

      described_class.call(app_record)

      expect(Apps::Volumes).to have_received(:remove!).with(server, "wokku-foo-old")
      expect(Sentry).to have_received(:capture_exception).once
      expect(AppRecord.where(id: app_record.id)).not_to exist
    end

    it "never touches the host when the app has no data folders" do
      plain = create(:app_record, server: server)

      described_class.call(plain)

      expect(Apps::Volumes).not_to have_received(:exists?)
    end
  end

  it "never references Dokku:: anywhere in the destroyer" do
    source = File.read(Wokku::Engine.root.join("app/services/apps/destroyer.rb"))
    expect(source).not_to match(/Dokku::/)
  end
end
