require "rails_helper"

RSpec.describe Lifecycle::Ops, "health block" do
  let(:server) { create(:server, auto_healthchecks_enabled: true) }
  let(:app) { create(:app_record, server: server, container_port: 3000) }

  before do
    create(:dyno_allocation, app_record: app, dyno_tier: create(:dyno_tier), process_type: "web")
    allow(described_class).to receive(:live_web_spec).and_return([ nil, nil ])
    create(:deploy, :succeeded, :wokkud, app_record: app, formation_json: { "web" => "puma" })
  end

  it "sends no health key with the flag off" do
    server.update!(auto_healthchecks_enabled: false)
    op = described_class.converge!(app, wait: false)
    expect(op.params["services"]["web"]).not_to have_key("health")
  end

  it "sends the block and does not stamp applied_at when not waiting" do
    op = described_class.converge!(app, wait: false)
    expect(op.params["services"]["web"]["health"]).to include("mode" => "auto", "port" => 3000)
    expect(app.reload.health_check_applied_at).to be_nil
  end

  it "stamps applied_at after a succeeded op" do
    allow(described_class).to receive(:issue!).and_wrap_original do |m, *a, **kw|
      m.call(*a, **kw.merge(wait: false)).tap { |op| op.update!(status: :succeeded) }
    end
    described_class.converge!(app, wait: true)
    expect(app.reload.health_check_applied_at).to be_present
  end

  # wokkud's started_at is when the task went running, during the op: applied_at
  # must be no later than that, or the heartbeat never sees a pass.
  it "stamps applied_at as of the op's issue so a task started during the op passes" do
    issued_at = Time.utc(2026, 12, 17, 10, 0, 0)
    travel_to(issued_at)
    allow(described_class).to receive(:issue!).and_wrap_original do |m, *a, **kw|
      m.call(*a, **kw.merge(wait: false)).tap { |op| travel(45.seconds); op.update!(status: :succeeded) }
    end
    described_class.converge!(app, wait: true)
    expect(app.reload.health_check_applied_at).to eq(issued_at)

    server.record_heartbeat!(vitals: { "docker" => "ok" },
      tasks: [ { "app" => app.name, "process" => "web", "state" => "running", "started_at" => (issued_at + 20).iso8601 } ])
    expect(app.reload.health_check_passed_at).to be_present
  end

  it "does not stamp under a path check (the marker means passed the automatic one)" do
    app.update!(health_check_mode: "path", health_check_path: "/up")
    allow(described_class).to receive(:issue!).and_wrap_original do |m, *a, **kw|
      m.call(*a, **kw.merge(wait: false)).tap { |op| op.update!(status: :succeeded) }
    end
    described_class.converge!(app, wait: true)
    expect(app.reload.health_check_applied_at).to be_nil
  end

  it "does not stamp without a health block" do
    server.update!(auto_healthchecks_enabled: false)
    allow(described_class).to receive(:issue!).and_wrap_original do |m, *a, **kw|
      m.call(*a, **kw.merge(wait: false)).tap { |op| op.update!(status: :succeeded) }
    end
    described_class.converge!(app, wait: true)
    expect(app.reload.health_check_applied_at).to be_nil
  end
end
