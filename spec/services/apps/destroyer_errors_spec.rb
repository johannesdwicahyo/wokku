require "rails_helper"

RSpec.describe Apps::Destroyer, "error cleanup" do
  let(:app) { create(:app_record) }

  it "removes the app's issues, events and day rows" do
    issue = create(:error_issue, app_record: app)
    create(:error_event, error_issue: issue)
    create(:error_issue_day, error_issue: issue)

    result = described_class.call(app)

    expect(result.warnings).to be_empty
    expect(ErrorIssue.where(app_record_id: app.id)).to be_empty
    expect(ErrorEvent.where(error_issue_id: issue.id)).to be_empty
    expect(ErrorIssueDay.where(error_issue_id: issue.id)).to be_empty
  end
end
