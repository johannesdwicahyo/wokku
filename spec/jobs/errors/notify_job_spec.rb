# frozen_string_literal: true

require "rails_helper"

RSpec.describe Errors::NotifyJob, type: :job do
  include ActiveJob::TestHelper

  let(:app) { create(:app_record) }
  let!(:admin) { create(:team_membership, team: app.team, role: :admin).user }
  let!(:member) { create(:team_membership, team: app.team, role: :member).user }
  let(:issue) { create(:error_issue, app_record: app) }

  before { ActionMailer::Base.deliveries.clear }

  def run(issues, reason = "new") = described_class.perform_now(Array(issues).map(&:id), reason)

  it "emails admins only and stamps last_notified_at" do
    run(issue)
    expect(ActionMailer::Base.deliveries.size).to eq(1)
    expect(ActionMailer::Base.deliveries.first.to).to eq([ admin.email ])
    expect(issue.reload.last_notified_at).to be_present
  end

  it "sends one combined email for several issues" do
    run([ issue, create(:error_issue, app_record: app) ])
    expect(ActionMailer::Base.deliveries.size).to eq(1)
  end

  it "skips once the daily cap is reached" do
    Wokku.config.error_limits_for(app)[:emails_per_day].times { create(:error_issue, app_record: app, last_notified_at: Time.current) }
    run(issue)
    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it "skips ignored issues" do
    issue.update!(status: :ignored)
    run(issue)
    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it "skips when the app has emails off" do
    app.update!(errors_email_enabled: false)
    run(issue)
    expect(ActionMailer::Base.deliveries).to be_empty
  end

  it "counts emails, not issues, against the daily cap" do
    run(Array.new(5) { create(:error_issue, app_record: app) })
    9.times { run(create(:error_issue, app_record: app)) }
    expect(ActionMailer::Base.deliveries.size).to eq(10)
    run(create(:error_issue, app_record: app))
    expect(ActionMailer::Base.deliveries.size).to eq(10)
  end

  it "sends the regressed subject for regressed issues" do
    run(issue, "regressed")
    expect(ActionMailer::Base.deliveries.first.subject).to start_with("[Wokku] Error is back in #{app.name}")
  end
end
