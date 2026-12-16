require "rails_helper"

RSpec.describe Traffic::Evaluate do
  let(:app) { create(:app_record) }
  let(:now) { Time.utc(2026, 12, 16, 12, 1) }
  # newest closed bucket starts at 11:55; slot(1) is the one before it, etc.
  def slot(n) = Time.utc(2026, 12, 16, 11, 55) - (n * 5).minutes

  def bucket(n, ok: 0, e4: 0, e5: 0, p95: nil, **flags)
    create(:request_aggregate, app_record: app, bucket_start: slot(n), count_2xx: ok,
           error_4xx: e4, error_5xx: e5, p95_ms: p95, **flags)
  end

  def run = described_class.call(app, now: now)
  def open_alert(kind) = AppTrafficAlert.open_for(app, kind)

  describe "errors_high" do
    it "does not open under 20 5xx per bucket, even at 6%" do
      bucket(1, ok: 94, e5: 6)
      bucket(0, ok: 94, e5: 6)
      expect(run).to eq([])
      expect(AppTrafficAlert.count).to eq(0)
    end

    it "opens at 24 5xx of 400 (6%) in two buckets, once" do
      bucket(1, ok: 376, e5: 24)
      bucket(0, ok: 376, e5: 24)
      transitions = run
      alert = open_alert("errors_high")
      expect(transitions).to eq([ [ alert, :opened ] ])
      expect(alert.opened_at).to eq(slot(0) + 5.minutes)
      expect(alert.trigger["buckets"].first).to include("error_5xx" => 24, "total" => 400)
      expect(run).to eq([])
    end

    it "closes after two buckets at 1%" do
      alert = create(:app_traffic_alert, app_record: app, kind: "errors_high", opened_at: slot(3))
      bucket(3, ok: 376, e5: 24)
      bucket(1, ok: 396, e5: 4)
      bucket(0, ok: 396, e5: 4)
      expect(run).to eq([ [ alert, :closed ] ])
      expect(alert.reload.closed_at).to eq(slot(0) + 5.minutes)
      expect(run).to eq([])
    end

    it "reports no :closed when an overlapping run already closed the alert" do
      alert = create(:app_traffic_alert, app_record: app, kind: "errors_high", opened_at: slot(3))
      stale = AppTrafficAlert.find(alert.id) # loaded before the other run closed it
      allow(AppTrafficAlert).to receive(:open_for).and_call_original
      allow(AppTrafficAlert).to receive(:open_for).with(app, "errors_high").and_return(stale)
      alert.update!(closed_at: slot(2))
      bucket(1, ok: 396, e5: 4)
      bucket(0, ok: 396, e5: 4)
      expect(run).to eq([])
      expect(alert.reload.closed_at).to eq(slot(2))
    end

    it "lets ignored buckets neither break nor extend a streak" do
      bucket(2, ok: 376, e5: 24)
      bucket(1, ok: 400, asleep_or_waking: true) # would break the streak if counted
      bucket(0, ok: 376, e5: 24)
      expect(run.map(&:last)).to eq([ :opened ])
    end

    it "does not open on bad, good, bad" do
      bucket(2, ok: 376, e5: 24)
      bucket(1, ok: 400)
      bucket(0, ok: 376, e5: 24)
      expect(run).to eq([])
    end

    it "does not open on a single bad bucket (one ignored for gap)" do
      bucket(1, ok: 376, e5: 24, gap: true)
      bucket(0, ok: 376, e5: 24)
      expect(run).to eq([])
    end

    it "ignores buckets that have not closed yet" do
      bucket(1, ok: 376, e5: 24)
      create(:request_aggregate, app_record: app, bucket_start: Time.utc(2026, 12, 16, 12, 0),
             count_2xx: 376, error_5xx: 24)
      expect(run).to eq([])
    end

    it "never opens on 4xx" do
      bucket(1, e4: 400, p95: 50)
      bucket(0, e4: 400, p95: 50)
      expect(run).to eq([])
    end
  end

  describe "slow with a baseline" do
    before { allow(Traffic::Baseline).to receive(:p95_ms).and_return(300) }

    it "opens at p95 1000 ms with 60 requests, using the baseline before the streak" do
      bucket(1, ok: 60, p95: 1000)
      bucket(0, ok: 60, p95: 1000)
      expect(run.map(&:last)).to eq([ :opened ])
      expect(Traffic::Baseline).to have_received(:p95_ms).with(app, before: slot(1))
      expect(open_alert("slow").trigger).to include("baseline_ms" => 300, "p95_ms" => [ 1000, 1000 ])
    end

    it "does not open at p95 800 ms" do
      bucket(1, ok: 60, p95: 800)
      bucket(0, ok: 60, p95: 800)
      expect(run).to eq([])
    end

    it "closes under 600 ms twice, not at 600" do
      create(:app_traffic_alert, app_record: app, kind: "slow", opened_at: slot(4))
      bucket(1, ok: 60, p95: 600)
      bucket(0, ok: 60, p95: 590)
      expect(run).to eq([])
      bucket(-1, ok: 60, p95: 590)
      expect(described_class.call(app, now: now + 5.minutes).map(&:last)).to eq([ :closed ])
    end
  end

  describe "slow without a baseline (under 24 h of history)" do
    it "opens at 3000 ms and closes under 2000 ms" do
      bucket(1, ok: 60, p95: 2999)
      bucket(0, ok: 60, p95: 3000)
      expect(run).to eq([])
      bucket(-1, ok: 60, p95: 3000)
      expect(described_class.call(app, now: now + 5.minutes).map(&:last)).to eq([ :opened ])
      bucket(-2, ok: 60, p95: 1999)
      bucket(-3, ok: 60, p95: 1999)
      expect(described_class.call(app, now: now + 15.minutes).map(&:last)).to eq([ :closed ])
    end
  end

  it "never counts a 49-request bucket for slow" do
    bucket(1, ok: 49, p95: 9000)
    bucket(0, ok: 49, p95: 9000)
    expect(run).to eq([])
  end

  it "never creates an Incident" do
    bucket(1, ok: 376, e5: 24, p95: 9000)
    bucket(0, ok: 376, e5: 24, p95: 9000)
    expect { run }.not_to change(Incident, :count)
    expect(AppTrafficAlert.open.pluck(:kind)).to contain_exactly("errors_high", "slow")
  end

  it "treats a lost open race (unique index) as no transition" do
    create(:app_traffic_alert, app_record: app, kind: "errors_high", opened_at: slot(5))
    allow(AppTrafficAlert).to receive(:open_for).and_return(nil)
    bucket(1, ok: 376, e5: 24)
    bucket(0, ok: 376, e5: 24)
    expect(run).to eq([])
  end
end
