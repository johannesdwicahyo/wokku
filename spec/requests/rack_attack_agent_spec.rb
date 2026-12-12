# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Rack::Attack agent API throttles", type: :request do
  around do |example|
    Rack::Attack.enabled = true
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    Rack::Attack.reset!
    # Frozen clock: a run straddling a minute boundary would split the 1-min window.
    travel_to(Time.current.beginning_of_minute + 1.second) { example.run }
    Rack::Attack.enabled = false
    Rack::Attack.reset!
  end

  let(:agent_path) { "/api/v1/agent/cron/config" }
  let(:token) { SecureRandom.hex(32) }

  def agent_get(ip, bearer = token)
    headers = bearer ? { "Authorization" => "Bearer #{bearer}" } : {}
    get agent_path, headers: headers, env: { "REMOTE_ADDR" => ip }
  end

  it "does not count authenticated agent requests against api/ip" do
    61.times do
      agent_get("10.20.0.1")
      expect(response).not_to have_http_status(:too_many_requests)
    end
  end

  it "keeps unauthenticated agent-path requests under api/ip" do
    60.times { agent_get("10.20.0.2", nil) }
    agent_get("10.20.0.2", nil)
    expect(response).to have_http_status(:too_many_requests)
  end

  it "keeps a malformed bearer under api/ip" do
    60.times { agent_get("10.20.0.3", "not-a-token") }
    agent_get("10.20.0.3", "not-a-token")
    expect(response).to have_http_status(:too_many_requests)
  end

  it "still throttles non-agent API requests per IP" do
    60.times { get "/api/v1/apps", env: { "REMOTE_ADDR" => "10.20.0.4" } }
    get "/api/v1/apps", env: { "REMOTE_ADDR" => "10.20.0.4" }
    expect(response).to have_http_status(:too_many_requests)
  end

  it "throttles the 601st request per token per minute" do
    600.times do
      agent_get("10.20.0.5")
      expect(response).not_to have_http_status(:too_many_requests)
    end
    agent_get("10.20.0.5")
    expect(response).to have_http_status(:too_many_requests)
  end

  it "gives each token its own budget, even from one IP" do
    other = SecureRandom.hex(32)
    600.times do
      agent_get("10.20.0.6")
      agent_get("10.20.0.6", other)
      expect(response).not_to have_http_status(:too_many_requests)
    end
    agent_get("10.20.0.6", other)
    expect(response).to have_http_status(:too_many_requests)
  end

  it "caps fake-bearer floods per IP with agent/ip" do
    1500.times { agent_get("10.20.0.8", SecureRandom.hex(32)) }
    agent_get("10.20.0.8", SecureRandom.hex(32))
    expect(response).to have_http_status(:too_many_requests)
  end

  it "lets 1200 requests across two tokens from one IP through" do
    other = SecureRandom.hex(32)
    600.times do
      agent_get("10.20.0.9")
      expect(response).not_to have_http_status(:too_many_requests)
      agent_get("10.20.0.9", other)
      expect(response).not_to have_http_status(:too_many_requests)
    end
  end

  describe "logs unit (/api/v1/agent/logs/*)" do
    def logs_get(ip, bearer = token)
      get "/api/v1/agent/logs/config", headers: { "Authorization" => "Bearer #{bearer}" }, env: { "REMOTE_ADDR" => ip }
    end

    it "does not spend the agent/token budget" do
      600.times { logs_get("10.20.0.10") }
      agent_get("10.20.0.10")
      expect(response).not_to have_http_status(:too_many_requests)
    end

    it "has its own 1200/min per-token bucket" do
      1200.times do
        logs_get("10.20.0.11")
        expect(response).not_to have_http_status(:too_many_requests)
      end
      logs_get("10.20.0.11")
      expect(response).to have_http_status(:too_many_requests)
      agent_get("10.20.0.11")
      expect(response).not_to have_http_status(:too_many_requests)
    end
  end

  it "never logs the raw token or its full digest" do
    lines = []
    allow(Rails.logger).to receive(:warn).and_wrap_original { |m, msg| lines << msg.to_s; m.call(msg) }

    601.times { agent_get("10.20.0.7") }

    expect(response).to have_http_status(:too_many_requests)
    throttled = lines.grep(/\[rack-attack\] throttled agent\/token/)
    expect(throttled).not_to be_empty
    expect(throttled.join).not_to include(token)
    expect(throttled.join).not_to include(Digest::SHA256.hexdigest(token))
  end
end
