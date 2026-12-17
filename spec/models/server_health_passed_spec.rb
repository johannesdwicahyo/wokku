require "rails_helper"

RSpec.describe Server, "#record_heartbeat! health check passed marker" do
  let(:server) { create(:server) }
  let(:applied) { Time.utc(2026, 12, 17, 10, 0, 0) }
  let!(:app) { create(:app_record, server: server, health_check_applied_at: applied) }

  def beat(state:, started_at:, process: "web")
    server.record_heartbeat!(vitals: { "docker" => "ok" },
      tasks: [ { "app" => app.name, "process" => process, "state" => state, "started_at" => started_at } ])
    app.reload.health_check_passed_at
  end

  it "stamps a running web task that started after the check went on" do
    expect(beat(state: "running", started_at: (applied + 60).iso8601)).to be_present
  end

  it "ignores a task that started before the check went on" do
    expect(beat(state: "running", started_at: (applied - 60).iso8601)).to be_nil
  end

  it "ignores a task still starting" do
    expect(beat(state: "starting", started_at: (applied + 60).iso8601)).to be_nil
  end

  it "ignores other processes and junk timestamps without breaking the beat" do
    expect(beat(state: "running", started_at: (applied + 60).iso8601, process: "worker")).to be_nil
    expect(beat(state: "running", started_at: "not-a-time")).to be_nil
    expect(app.live_containers).to be_present
  end

  it "keeps the first pass time" do
    app.update!(health_check_passed_at: applied + 30)
    beat(state: "running", started_at: (applied + 60).iso8601)
    expect(app.reload.health_check_passed_at).to eq(applied + 30)
  end
end
