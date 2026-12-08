# frozen_string_literal: true

require "rails_helper"

RSpec.describe DatabaseService, "restore copy" do
  let(:server) { create(:server) }
  let(:source) { create(:database_service, server: server) }

  def copy_of(src, status: :running)
    create(:database_service, server: server, restore_copy_source_id: src.id, status: status)
  end

  it "restore_copy? reflects the source id" do
    expect(source.restore_copy?).to be false
    expect(copy_of(source).restore_copy?).to be true
  end

  it "restore_copies scope returns only copies" do
    copy = copy_of(source)
    expect(described_class.restore_copies).to contain_exactly(copy)
  end

  describe "#active_restore_copy" do
    it "returns a creating or running copy" do
      copy = copy_of(source, status: :creating)
      expect(source.active_restore_copy).to eq(copy)
      copy.running!
      expect(source.active_restore_copy).to eq(copy)
    end

    it "ignores errored copies and other sources' copies" do
      copy_of(source, status: :error)
      copy_of(create(:database_service, server: server))
      expect(source.active_restore_copy).to be_nil
    end
  end

  it "auto_backup? is false for a copy even on a basic tier" do
    ServiceTier.find_or_create_by!(name: "basic", service_type: "postgres") do |t|
      t.monthly_price_cents = 50000
      t.available = true
    end
    source.update!(tier_name: "basic")
    copy = copy_of(source)
    copy.update!(tier_name: "basic")
    expect(source.auto_backup?).to be true
    expect(copy.auto_backup?).to be false
  end

  it "farewell_snapshot! never calls BackupService for a copy" do
    # Every earlier early-return in farewell_snapshot! must pass, so only the
    # restore_copy? guard stands between this copy and a BackupService call.
    # (basic tier has on_destroy_snapshot: false; shared_free is the policy that snapshots.)
    BackupDestination.create!(
      server: server, provider: "r2", bucket: "test-bucket",
      endpoint_url: "https://example.r2.cloudflarestorage.com",
      access_key_id: "k", secret_access_key: "s", region: "auto",
      path_prefix: "dbs/test", retention_days: 30, enabled: true
    )
    copy = copy_of(source)
    copy.update!(tier_name: "shared_free", service_type: "postgres")
    expect(BackupService).not_to receive(:new)
    copy.farewell_snapshot!
  end

  it "exposes the TTL and size cap" do
    expect(described_class::RESTORE_COPY_TTL).to eq(24.hours)
    expect(described_class::RESTORE_COPY_MAX_BYTES).to eq(10.gigabytes)
  end

  describe "shape (builder on)" do
    before do
      allow(Wokku.config).to receive(:resource_builder?).and_return(true)
      ServiceTier.create!(service_type: "postgres", name: "standard", spec: { "memory_mb" => 1024, "storage_gb" => 8 })
    end

    it "skips shape_from_tier for a restore copy" do
      copy = create(:database_service, server: server, restore_copy_source_id: source.id, tier_name: "standard")
      expect([ copy.reload.cpu, copy.memory_mb ]).to eq([ nil, nil ])
    end

    it "still shapes a normal basic database" do
      expect(create(:database_service, server: server, tier_name: "standard").reload.memory_mb).to eq(1024)
    end
  end
end
