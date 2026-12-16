# frozen_string_literal: true

require "rails_helper"

RSpec.describe TrafficMailer, type: :mailer do
  let(:app) { create(:app_record, name: "shop") }
  let(:alert) do
    create(:app_traffic_alert, app_record: app, kind: "slow", trigger: { "p95_ms" => [ 3600, 3800 ], "baseline_ms" => nil })
  end

  it "renders subject, copy and monitor link" do
    mail = described_class.alert(alert, "app_slow", [ "a@example.com" ])
    expect(mail.to).to eq([ "a@example.com" ])
    expect(mail.subject).to eq("[Wokku] shop got slower")
    expect(mail.html_part.body.to_s).to include("shop got slower: p95 3.8 s.").and include("/dashboard/apps/#{app.id}/monitor")
    expect(mail.text_part.body.to_s).to include("/monitor")
  end

  it "has an Indonesian subject" do
    I18n.with_locale(:id) do
      expect(described_class.alert(alert, "app_slow", [ "a@example.com" ]).subject).to eq("[Wokku] shop jadi lebih lambat")
    end
  end
end
