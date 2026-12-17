require "rails_helper"

RSpec.describe HealthCheckMailer, type: :mailer do
  let(:app) do
    create(:app_record, name: "shop", health_check_mode: "off",
           health_check_fallback_reason: "no answer on port 3000 (connection refused)")
  end

  it "explains the fallback with the reason, the fix and the app link" do
    app.env_vars.create!(key: "SECRET_KEY", value: "s3cr3t-value")
    mail = described_class.fallback(app, [ "a@example.com" ])
    expect(mail.to).to eq([ "a@example.com" ])
    expect(mail.subject).to eq("Health check turned off for shop")
    [ mail.text_part, mail.html_part ].each do |part|
      body = part.body.to_s
      expect(body).to include("no answer on port 3000 (connection refused)")
        .and include("wokku health:set shop /up")
        .and include("/dashboard/apps/#{app.id}/releases#health-check")
      expect(body).not_to include("s3cr3t-value")
    end
  end
end
