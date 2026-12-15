require "rails_helper"

RSpec.describe ErrorIssue do
  it "has valid factories" do
    expect(build(:error_issue)).to be_valid
    expect(build(:error_event)).to be_valid
    expect(build(:error_issue_day)).to be_valid
  end

  it "defaults to open with a zero count" do
    issue = described_class.new
    expect(issue).to be_open
    expect(issue.event_count).to eq(0)
  end

  it "is unique per (app, fingerprint)" do
    a = create(:error_issue)
    dup = build(:error_issue, app_record: a.app_record, fingerprint: a.fingerprint)
    expect(dup).not_to be_valid
    expect { dup.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    expect(build(:error_issue, fingerprint: a.fingerprint)).to be_valid
  end

  it "is removed with its app" do
    issue = create(:error_issue)
    create(:error_event, error_issue: issue)
    create(:error_issue_day, error_issue: issue)
    expect { issue.app_record.destroy }.to change(described_class, :count).by(-1)
      .and change(ErrorEvent, :count).by(-1).and change(ErrorIssueDay, :count).by(-1)
  end

  describe "#payload_sample" do
    it "is nil without events" do
      expect(create(:error_issue).payload_sample).to be_nil
    end

    it "is the latest event's decoded payload" do
      issue = create(:error_issue)
      create(:error_event, error_issue: issue, occurred_at: 2.hours.ago, payload: ErrorEvent.encode("message" => "old"))
      create(:error_event, error_issue: issue, occurred_at: 1.minute.ago, payload: ErrorEvent.encode("message" => "new"))
      expect(issue.payload_sample).to eq("message" => "new")
    end
  end

  describe ".since_release" do
    it "returns issues first seen in that release or later" do
      app = create(:app_record)
      r1 = create(:release, app_record: app)
      r2 = create(:release, app_record: app)
      old = create(:error_issue, app_record: app, first_release: r1)
      fresh = create(:error_issue, app_record: app, first_release: r2)
      none = create(:error_issue, app_record: app, first_release: nil)
      expect(described_class.since_release(r2)).to contain_exactly(fresh, none)
      expect(described_class.since_release(r1)).to contain_exactly(old, fresh, none)
    end
  end

  describe "status changes" do
    let(:issue) { create(:error_issue) }

    it "resolve! stamps resolved_at once; reopen! clears it; ignore! only sets status" do
      issue.resolve!
      first = issue.reload.resolved_at
      expect(issue).to be_resolved
      travel(1.hour) { issue.resolve! }
      expect(issue.reload.resolved_at).to eq(first)
      issue.reopen!
      expect(issue.reload).to have_attributes(status: "open", resolved_at: nil)
      issue.ignore!
      expect(issue.reload).to be_ignored
    end

    it "change_status! maps a status name to its transition" do
      issue.change_status!("resolved")
      expect(issue.reload.resolved_at).to be_present
      issue.change_status!("open")
      expect(issue.reload.resolved_at).to be_nil
    end
  end

  describe ErrorEvent do
    it "round-trips gzip JSON" do
      bytes = described_class.encode("a" => [ 1, 2 ])
      expect(bytes.bytes.first(2)).to eq([ 0x1f, 0x8b ])
      expect(build(:error_event, payload: bytes).payload_hash).to eq("a" => [ 1, 2 ])
    end
  end
end
