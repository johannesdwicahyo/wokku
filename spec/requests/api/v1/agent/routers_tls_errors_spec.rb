require "rails_helper"

RSpec.describe "Agent router tls_allowed for the errors host" do
  let(:server) { create(:server) }

  def ask(domain) = get("/api/v1/agent/router/tls_allowed", params: { domain: domain, token: server.ingest_token })

  it "allows the errors host when errors are enabled, and still refuses random hosts" do
    server.update!(wokkud_errors_enabled: true, errors_host: "errors.example.com")
    ask("ERRORS.example.com")
    expect(response).to have_http_status(:ok)
    ask("random.example.org")
    expect(response.status).to be >= 400
  end

  it "refuses the errors host when errors are disabled" do
    server.update!(errors_host: "errors.example.com")
    ask("errors.example.com")
    expect(response.status).to be >= 400
  end
end
