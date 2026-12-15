require "rails_helper"

RSpec.describe AppRecord, "errors" do
  let(:server) { create(:server, wokkud_errors_enabled: true, errors_host: "errors.example.com") }
  let(:app) { create(:app_record, server: server) }

  it "generates a 32-hex public key on create" do
    expect(app.errors_public_key).to match(/\A\h{32}\z/)
  end

  it "builds the DSN" do
    expect(app.errors_dsn).to eq("https://#{app.errors_public_key}@errors.example.com/#{app.id}")
  end

  it "has no DSN when the server flag is off" do
    server.update!(wokkud_errors_enabled: false)
    expect(app.errors_dsn).to be_nil
  end

  it "rotates the key" do
    expect { app.rotate_errors_key! }.to change { app.reload.errors_public_key }
    expect(app.errors_public_key).to match(/\A\h{32}\z/)
  end

  it "deletes its issues with it" do
    create(:error_issue, app_record: app)
    expect { app.destroy }.to change(ErrorIssue, :count).by(-1)
  end
end
