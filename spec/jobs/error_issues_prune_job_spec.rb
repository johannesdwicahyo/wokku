require "rails_helper"

RSpec.describe ErrorIssuesPruneJob do
  let(:app) { create(:app_record) }

  before { allow(Wokku.config).to receive(:error_limits_for).and_return(retention_days: 30) }

  def event(issue, age, payload: ErrorEvent.encode({ "m" => 1 }))
    create(:error_event, error_issue: issue, occurred_at: age.ago, received_at: age.ago, created_at: age.ago, payload: payload)
  end

  it "deletes events older than retention and keeps newer ones" do
    issue = create(:error_issue, app_record: app, last_seen_at: 1.day.ago)
    old = event(issue, 31.days)
    fresh = event(issue, 29.days)
    described_class.perform_now
    expect(ErrorEvent.exists?(old.id)).to be false
    expect(ErrorEvent.exists?(fresh.id)).to be true
  end

  it "deletes an issue last seen past retention, with its events and days" do
    issue = create(:error_issue, app_record: app, last_seen_at: 31.days.ago)
    event(issue, 31.days)
    create(:error_issue_day, error_issue: issue, day: 31.days.ago.to_date)
    kept = create(:error_issue, app_record: app, last_seen_at: 29.days.ago)
    described_class.perform_now
    expect(ErrorIssue.exists?(issue.id)).to be false
    expect(ErrorEvent.where(error_issue_id: issue.id)).to be_empty
    expect(ErrorIssueDay.where(error_issue_id: issue.id)).to be_empty
    expect(ErrorIssue.exists?(kept.id)).to be true
  end

  it "deletes day rows older than retention, keeping newer ones" do
    issue = create(:error_issue, app_record: app, last_seen_at: 1.day.ago)
    old = create(:error_issue_day, error_issue: issue, day: 31.days.ago.to_date)
    fresh = create(:error_issue_day, error_issue: issue, day: 29.days.ago.to_date)
    described_class.perform_now
    expect(ErrorIssueDay.where(error_issue_id: issue.id).pluck(:day)).to eq([ fresh.day ])
    expect(old.day).to be < fresh.day
  end

  it "deletes payload-less dedupe rows after 24 hours, keeps younger ones and payload rows" do
    issue = create(:error_issue, app_record: app, last_seen_at: 1.hour.ago)
    stale = event(issue, 25.hours, payload: nil)
    young = event(issue, 1.hour, payload: nil)
    with_payload = event(issue, 25.hours)
    described_class.perform_now
    expect(ErrorEvent.exists?(stale.id)).to be false
    expect(ErrorEvent.exists?(young.id)).to be true
    expect(ErrorEvent.exists?(with_payload.id)).to be true
  end

  it "uses each app's own retention" do
    allow(Wokku.config).to receive(:error_limits_for) { |a| { retention_days: a.id == app.id ? 7 : 30 } }
    issue = create(:error_issue, app_record: app, last_seen_at: 1.day.ago)
    e = event(issue, 8.days)
    described_class.perform_now
    expect(ErrorEvent.exists?(e.id)).to be false
  end

  it "keeps going when one app fails" do
    bad = create(:app_record)
    create(:error_issue, app_record: bad)
    allow(Wokku.config).to receive(:error_limits_for) { |a| a.id == bad.id ? raise("boom") : { retention_days: 30 } }
    issue = create(:error_issue, app_record: app, last_seen_at: 31.days.ago)
    described_class.perform_now
    expect(ErrorIssue.exists?(issue.id)).to be false
  end
end
