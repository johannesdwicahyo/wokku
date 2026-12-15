# frozen_string_literal: true

require "rails_helper"

RSpec.describe Errors::Ingest do
  let(:server) { create(:server) }
  let(:app_rec) { create(:app_record, server: server) }
  let(:now) { Time.current.utc }

  def ev(id, **over)
    { "event_id" => id, "level" => "error", "timestamp" => now.iso8601(6),
      "exception" => { "values" => [ { "type" => "RuntimeError", "value" => "boom",
        "stacktrace" => { "frames" => [ { "module" => "App", "function" => "go", "in_app" => true } ] } } ] } }.merge(over)
  end

  def line(event, received_at: now, app: app_rec)
    { "app_id" => app.id, "received_at" => received_at.iso8601(9), "event" => event }
  end

  def ingest(*lines) = described_class.call(server: server, lines: lines)
  def hexid(n) = n.to_s(16).rjust(32, "0")

  it "creates an issue, event and day row and enqueues a new notification" do
    expect { expect(ingest(line(ev(hexid(1))))).to eq(1) }.to have_enqueued_job(Errors::NotifyJob)
    issue = ErrorIssue.sole
    expect(issue).to have_attributes(title: "RuntimeError: boom", culprit: "App in go", event_count: 1, level: "error", status: "open")
    expect(issue.error_events.sole.first).to be(true)
    expect(issue.error_issue_days.sole).to have_attributes(day: now.to_date, count: 1)
    expect(Errors::NotifyJob).to have_been_enqueued.with([ issue.id ], "new")
  end

  it "is idempotent on event_id" do
    expect(ingest(line(ev(hexid(1))), line(ev(hexid(1))))).to eq(1)
    expect(ingest(line(ev(hexid(1))))).to eq(0)
    issue = ErrorIssue.sole
    expect(issue.event_count).to eq(1)
    expect(issue.error_issue_days.sole.count).to eq(1)
  end

  it "keeps the first plus the latest 10 samples" do
    lines = (1..15).map { |i| line(ev(hexid(i), "timestamp" => (now + i).iso8601(6)), received_at: now + i) }
    ingest(*lines)
    issue = ErrorIssue.sole
    expect(issue.event_count).to eq(15)
    expect(issue.error_events.count).to eq(15)
    expect(issue.error_events.where.not(payload: nil).count).to eq(11)
    expect(issue.error_events.find_by(first: true).event_id).to eq(hexid(1))
    expect(issue.error_events.where(first: false).where.not(payload: nil).pluck(:event_id)).to match_array((6..15).map { |i| hexid(i) })
    expect(issue.payload_sample).to be_a(Hash)
  end

  it "does not double-count a re-posted batch whose samples were pruned" do
    lines = (1..15).map { |i| line(ev(hexid(i), "timestamp" => (now + i).iso8601(6)), received_at: now + i) }
    ingest(*lines)
    expect(ingest(*lines)).to eq(0)
    issue = ErrorIssue.sole
    expect(issue.event_count).to eq(15)
    expect(issue.error_issue_days.sole.count).to eq(15)
    expect(issue.error_events.count).to eq(15)
    expect(issue.error_events.where.not(payload: nil).count).to eq(11)
  end

  it "stores a line with an unparseable received_at using the current time" do
    expect(ingest(line(ev(hexid(1)).except("timestamp"), received_at: now).merge("received_at" => "2026-99-99"))).to eq(1)
    expect(ErrorEvent.sole.received_at).to be_within(1.minute).of(Time.current)
  end

  it "still enqueues notifications for committed issues when a later line raises" do
    other = ev(hexid(2), "exception" => { "values" => [ { "type" => "Other", "value" => "x" } ] })
    allow(Errors::Fingerprint).to receive(:for).and_wrap_original do |m, e|
      raise "boom" if e["event_id"] == hexid(2)
      m.call(e)
    end
    expect { ingest(line(ev(hexid(1))), line(other)) }.to raise_error("boom")
    expect(Errors::NotifyJob).to have_been_enqueued.with([ ErrorIssue.sole.id ], "new")
  end

  it "stores the payload exactly as received" do
    e = ev(hexid(1), "extra" => { "k" => [ 1, "two" ] })
    ingest(line(e))
    expect(ErrorEvent.sole.payload_hash).to eq(e)
  end

  it "uses the event timestamp (string or epoch), else received_at" do
    ingest(line(ev(hexid(1), "timestamp" => 1_700_000_000.5)))
    expect(ErrorEvent.sole.occurred_at.to_f).to eq(1_700_000_000.5)
    ErrorEvent.delete_all
    ingest(line(ev(hexid(2)).except("timestamp"), received_at: now - 5))
    expect(ErrorEvent.sole.occurred_at.to_i).to eq((now - 5).to_i)
  end

  describe "release mapping" do
    it "uses the v<N> release from the event" do
      create(:release, app_record: app_rec)
      r3 = create(:release, app_record: app_rec, version: 3)
      ingest(line(ev(hexid(1), "release" => "v3")))
      expect(ErrorIssue.sole.first_release_id).to eq(r3.id)
      expect(ErrorEvent.sole.release).to eq("v3")
    end

    it "falls back to the release live at first_seen_at" do
      old = create(:release, app_record: app_rec, created_at: 2.days.ago)
      create(:release, app_record: app_rec, created_at: 1.day.from_now)
      ingest(line(ev(hexid(1))))
      expect(ErrorIssue.sole.first_release_id).to eq(old.id)
    end
  end

  describe "status" do
    let(:fp) { Errors::Fingerprint.for(ev("x")) }

    it "regresses a resolved issue and notifies" do
      issue = create(:error_issue, app_record: app_rec, fingerprint: fp, status: "resolved", resolved_at: 1.hour.ago)
      expect { ingest(line(ev(hexid(1)))) }.to have_enqueued_job(Errors::NotifyJob).with([ issue.id ], "regressed")
      expect(issue.reload).to have_attributes(status: "open", event_count: 2)
      expect(issue.regressed_at).to be_present
    end

    it "does not regress on an event received before resolution" do
      issue = create(:error_issue, app_record: app_rec, fingerprint: fp, status: "resolved", resolved_at: 1.hour.from_now)
      expect { ingest(line(ev(hexid(1)))) }.not_to have_enqueued_job(Errors::NotifyJob)
      expect(issue.reload.status).to eq("resolved")
    end

    it "never notifies for ignored issues" do
      issue = create(:error_issue, app_record: app_rec, fingerprint: fp, status: "ignored")
      expect { ingest(line(ev(hexid(1)))) }.not_to have_enqueued_job(Errors::NotifyJob)
      expect(issue.reload.event_count).to eq(2)
    end
  end

  it "enqueues once per reason with deduped ids" do
    other = ev(hexid(9), "exception" => { "values" => [ { "type" => "Other", "value" => "x" } ] })
    expect { ingest(line(ev(hexid(1))), line(ev(hexid(2))), line(other)) }.to have_enqueued_job(Errors::NotifyJob).exactly(:once)
  end

  it "skips lines for apps not on the server" do
    expect(ingest(line(ev(hexid(1)), app: create(:app_record)))).to eq(0)
  end
end
