# frozen_string_literal: true

require "rails_helper"

RSpec.describe ErrorsMailer, type: :mailer do
  let(:app) { create(:app_record, name: "shop") }
  let(:issue) { create(:error_issue, app_record: app, title: "<script>alert(1)</script>", culprit: "a.rb in <b>x</b>", event_count: 7) }

  it "escapes event text in html and links to issue, logs and settings" do
    mail = described_class.issue([ issue ], "new", [ "a@example.com" ])
    html = mail.html_part.body.to_s
    expect(mail.to).to eq([ "a@example.com" ])
    expect(mail.subject).to eq("[Wokku] New error in shop: <script>alert(1)</script>")
    expect(html).not_to include("<script>")
    expect(html).to include("&lt;script&gt;")
    expect(html).to include("/issues/#{issue.id}")
    expect(html).to include("/dashboard/apps/#{app.id}/issues\"")
    expect(mail.text_part.body.to_s).to include("/logs?")
  end

  it "uses a count subject for several and a regressed subject" do
    other = create(:error_issue, app_record: app)
    expect(described_class.issue([ issue, other ], "new", [ "a@example.com" ]).subject).to eq("[Wokku] 2 new errors in shop")
    expect(described_class.issue([ other ], "regressed", [ "a@example.com" ]).subject).to eq("[Wokku] Error is back in shop: RuntimeError: boom")
  end

  it "has an Indonesian subject" do
    I18n.with_locale(:id) do
      expect(described_class.issue([ issue ], "new", [ "a@example.com" ]).subject).to start_with("[Wokku] Error baru di shop")
    end
  end
end
