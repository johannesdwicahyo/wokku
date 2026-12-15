require "rails_helper"

RSpec.describe Lifecycle::Ops, "errors env" do
  let(:server) { create(:server, wokkud_errors_enabled: true, errors_host: "errors.example.com") }
  let(:app) { create(:app_record, server: server) }
  let(:tier) { create(:dyno_tier) }

  before do
    create(:dyno_allocation, app_record: app, dyno_tier: tier, process_type: "web")
    allow(described_class).to receive(:live_web_spec).and_return([ nil, nil ])
    app.env_vars.create!(key: "FOO", value: "bar")
    create(:deploy, :succeeded, :wokkud, app_record: app, formation_json: { "web" => "puma" })
  end

  # One live op per app: clear between the two issuing paths.
  def converge_env = described_class.converge!(app, wait: false).params["env"].tap { LifecycleOp.delete_all }
  def run_env = described_class.run!(app, "echo hi", wait: false).params["env"].tap { LifecycleOp.delete_all }

  context "with errors enabled" do
    before { app.releases.create! }

    it "injects DSN, release and environment under the app env on converge and run" do
      [ converge_env, run_env ].each do |env|
        expect(env).to include("FOO" => "bar", "SENTRY_DSN" => app.errors_dsn,
                               "SENTRY_RELEASE" => "v#{app.releases.maximum(:version)}",
                               "SENTRY_ENVIRONMENT" => "production")
      end
    end

    it "omits SENTRY_RELEASE when the app has no release" do
      app.releases.destroy_all
      expect(converge_env).to include("SENTRY_DSN" => app.errors_dsn)
      expect(converge_env).not_to have_key("SENTRY_RELEASE")
    end

    it "injects nothing when the app sets its own SENTRY_DSN" do
      app.env_vars.create!(key: "SENTRY_DSN", value: "https://own@example.com/1")
      [ converge_env, run_env ].each do |env|
        expect(env["SENTRY_DSN"]).to eq("https://own@example.com/1")
        expect(env.keys.grep(/SENTRY_(RELEASE|ENVIRONMENT)/)).to be_empty
      end
    end
  end

  it "injects nothing when the flag is off" do
    server.update!(wokkud_errors_enabled: false)
    expect(converge_env.keys.grep(/SENTRY/)).to be_empty
    expect(run_env.keys.grep(/SENTRY/)).to be_empty
  end

  it "injects nothing for an app without a server" do
    expect(described_class.send(:errors_env, AppRecord.new, nil)).to eq({})
  end
end
