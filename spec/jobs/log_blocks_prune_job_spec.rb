require "rails_helper"

RSpec.describe LogBlocksPruneJob do
  let(:root) { Pathname.new(Dir.mktmpdir) }
  let(:app) { create(:app_record) }

  before do
    stub_const("ENV", ENV.to_hash.merge("WOKKU_LOGS_STORE" => root.to_s))
    allow(Wokku.config).to receive(:log_retention_days_for).and_return(1)
  end

  after { FileUtils.rm_rf(root) }

  def block(app, ended_at, name)
    rel = "#{app.id}/2026-12-10/#{name}.ndjson.gz"
    FileUtils.mkdir_p(root.join(rel).dirname)
    File.write(root.join(rel), "x")
    create(:log_block, app_record: app, started_at: ended_at - 1.minute, ended_at: ended_at, path: rel)
  end

  it "deletes expired blocks (row + file) and keeps fresh ones" do
    old = block(app, 2.days.ago, "old")
    fresh = block(app, 1.hour.ago, "fresh")
    described_class.perform_now
    expect(LogBlock.exists?(old.id)).to be false
    expect(root.join(old.path)).not_to exist
    expect(LogBlock.exists?(fresh.id)).to be true
    expect(root.join(fresh.path)).to exist
  end

  it "still deletes the row when the file is missing, and removes empty dirs" do
    old = block(app, 2.days.ago, "old")
    File.delete(root.join(old.path))
    described_class.perform_now
    expect(LogBlock.exists?(old.id)).to be false
    expect(root.join(app.id.to_s)).not_to exist
  end

  it "removes directories of apps that no longer exist but not symlinks" do
    ghost = root.join(SecureRandom.uuid)
    FileUtils.mkdir_p(ghost.join("2026-12-10"))
    File.write(ghost.join("2026-12-10/a.gz"), "x")
    outside = Pathname.new(Dir.mktmpdir)
    File.write(outside.join("keep"), "x")
    File.symlink(outside.to_s, root.join(SecureRandom.uuid).to_s)
    described_class.perform_now
    expect(ghost).not_to exist
    expect(outside.join("keep")).to exist
    FileUtils.rm_rf(outside)
  end
end
