require "rails_helper"
require "rake"

RSpec.describe "wokku:networks:reconverge" do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("wokku:networks:reconverge")
  end

  let!(:good) { create(:app_record, status: :running) }
  let!(:sleepy) { create(:app_record, status: :sleeping) }
  let!(:bad) { create(:app_record, status: :running) }

  # Fixture apps already in the DB are parked as stopped, so they only add to "skipped".
  let!(:others) { AppRecord.where.not(id: [ good.id, sleepy.id, bad.id ]).tap { _1.update_all(status: AppRecord.statuses[:stopped]) }.count }

  before do
    allow(Lifecycle::Ops).to receive(:current_image_ref).and_return("img:1")
    allow(Lifecycle::Ops).to receive(:converge!) do |app|
      raise "boom\nsecond line" if app == bad
    end
  end

  def run
    task = Rake::Task["wokku:networks:reconverge"]
    task.reenable
    old = $stdout
    $stdout = StringIO.new.tap { _1.sync = false }
    begin
      task.invoke
      $stdout.string
    ensure
      $stdout = old
    end
  end

  around do |ex|
    old = ENV.values_at("DRY_RUN", "BATCH")
    ex.run
    ENV["DRY_RUN"], ENV["BATCH"] = old
  end

  it "reconverges a crashed app with an image" do
    crashed = create(:app_record, status: :crashed)
    out = run
    expect(Lifecycle::Ops).to have_received(:converge!).with(crashed)
    expect(out.lines.last.strip).to eq("reconverged 2, failed 1, skipped #{1 + others}")
  end

  %w[0 abc -5 99999].each do |v|
    it "tolerates BATCH=#{v}" do
      ENV["BATCH"] = v
      expect { run }.not_to raise_error
      expect(Lifecycle::Ops).to have_received(:converge!).with(good)
    end
  end

  it "syncs stdout while running" do
    synced = nil
    allow(Lifecycle::Ops).to receive(:converge!) { synced = $stdout.sync }
    run
    expect(synced).to be(true)
  end

  it "reconverges running apps, continues past failures, skips the rest" do
    out = run
    expect(Lifecycle::Ops).to have_received(:converge!).with(good)
    expect(Lifecycle::Ops).to have_received(:converge!).with(bad)
    expect(Lifecycle::Ops).not_to have_received(:converge!).with(sleepy)
    expect(out).to include("ok #{good.name}", "FAIL #{bad.name}: boom")
    expect(out).not_to include("second line")
    expect(out.lines.last.strip).to eq("reconverged 1, failed 1, skipped #{1 + others}")
  end

  it "skips a running app with no current image" do
    allow(Lifecycle::Ops).to receive(:current_image_ref).with(good).and_return(nil)
    expect(run.lines.last.strip).to eq("reconverged 0, failed 1, skipped #{2 + others}")
  end

  it "calls nothing under DRY_RUN=1" do
    ENV["DRY_RUN"] = "1"
    out = run
    expect(Lifecycle::Ops).not_to have_received(:converge!)
    expect(out).to include("would reconverge #{good.name}")
    expect(out.lines.last.strip).to eq("reconverged 2, failed 0, skipped #{1 + others}")
  end
end
