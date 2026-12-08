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
    expect(BackupService).not_to receive(:new)
    copy_of(source).farewell_snapshot!
  end

  it "exposes the TTL and size cap" do
    expect(described_class::RESTORE_COPY_TTL).to eq(24.hours)
    expect(described_class::RESTORE_COPY_MAX_BYTES).to eq(10.gigabytes)
  end
end
