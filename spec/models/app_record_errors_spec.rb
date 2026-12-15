require "rails_helper"

RSpec.describe AppRecord, "errors" do
  let(:server) { create(:server, wokkud_errors_enabled: true, errors_host: "errors.example.com") }
  let(:app) { create(:app_record, server: server) }

  it "generates a 32-hex public key on create" do
    expect(app.errors_public_key).to match(/\A\h{32}\z/)
  end

  it "builds the DSN with the numeric project id (@sentry/node rejects non-numeric ones)" do
    expect(app.errors_dsn).to eq("https://#{app.errors_public_key}@errors.example.com/#{app.errors_project_id}")
    expect(app.errors_dsn).to match(%r{/\d+\z})
  end

  it "assigns each app a distinct project id from the sequence" do
    other = create(:app_record, server: server)
    expect(app.reload.errors_project_id).to be_a(Integer)
    expect(other.reload.errors_project_id).not_to eq(app.errors_project_id)
  end

  it "has no DSN when the server flag is off" do
    server.update!(wokkud_errors_enabled: false)
    expect(app.errors_dsn).to be_nil
  end

  it "gives distinct keys even when SecureRandom.hex is stubbed (other specs do)" do
    allow(SecureRandom).to receive(:hex).and_return("s3cret")
    a = create(:app_record, server: server)
    b = create(:app_record, server: server)
    expect([ a.errors_public_key, b.errors_public_key ]).to all(match(/\A\h{32}\z/))
    expect(a.errors_public_key).not_to eq(b.errors_public_key)
    a.rotate_errors_key!
    expect(a.errors_public_key).to match(/\A[0-9a-f]{32}\z/)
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
