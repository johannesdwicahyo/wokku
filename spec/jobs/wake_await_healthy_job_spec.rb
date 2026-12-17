# frozen_string_literal: true

require "rails_helper"

RSpec.describe WakeAwaitHealthyJob, type: :job do
  let(:app) { app_records(:one) }
  let(:woke) { Time.current }
  let(:deadline) { (woke + 180.seconds).iso8601 }
  let(:web) { { "process" => "web", "state" => "running", "started_at" => (woke + 5.seconds).iso8601, "exit_code" => 0 } }

  before do
    app.dyno_allocations.create!(process_type: "web", count: 1, dyno_tier: create(:dyno_tier, sleeps: true))
    app.update!(status: :sleeping, woke_at: woke, health_check_mode: "auto", health_check_passed_at: nil,
                health_check_fallback_at: nil, live_containers: [ web ])
  end

  it "routes once the web task runs after woke_at" do
    expect { described_class.perform_now(app.id, deadline) }.not_to have_enqueued_job(described_class)
    expect(app.reload).to be_running
  end

  it "re-enqueues in 3 s while still starting" do
    app.update!(live_containers: [ web.merge("state" => "starting") ])
    expect { described_class.perform_now(app.id, deadline) }.to have_enqueued_job(described_class).with(app.id, deadline)
    expect(app.reload).to be_sleeping
  end

  it "routes at the deadline without fallback when merely starting" do
    app.update!(live_containers: [ web.merge("state" => "starting") ])
    expect(Apps::HealthCheckFallback).not_to receive(:call)
    described_class.perform_now(app.id, 1.second.ago.iso8601)
    expect(app.reload).to be_running
  end

  it "falls back and restarts when the task died and the check never passed" do
    app.update!(live_containers: [ web.merge("state" => "starting", "exit_code" => 1) ])
    expect(Apps::HealthCheckFallback).to receive(:call).with(have_attributes(id: app.id), reason: /180 s after waking/)
    expect(Lifecycle::Ops).to receive(:converge!).with(have_attributes(id: app.id), restart: true)
    described_class.perform_now(app.id, 1.second.ago.iso8601)
    expect(app.reload).to be_running
  end

  it "falls back on a crash event since woke_at" do
    app.update!(live_containers: [ web.merge("state" => "starting") ])
    create(:crash_event, app_record: app, exited_at: woke + 1.second)
    expect(Apps::HealthCheckFallback).to receive(:call)
    allow(Lifecycle::Ops).to receive(:converge!)
    described_class.perform_now(app.id, 1.second.ago.iso8601)
  end

  it "does not fall back once the check has passed" do
    app.update!(live_containers: [ web.merge("state" => "starting", "exit_code" => 1) ], health_check_passed_at: Time.current)
    expect(Apps::HealthCheckFallback).not_to receive(:call)
    described_class.perform_now(app.id, 1.second.ago.iso8601)
    expect(app.reload).to be_running
  end

  it "no-ops when the app is no longer sleeping" do
    app.update!(status: :running)
    expect { described_class.perform_now(app.id, deadline) }.not_to have_enqueued_job(described_class)
  end

  it "no-ops for a missing app" do
    expect { described_class.perform_now("00000000-0000-7000-8000-000000000000", deadline) }.not_to raise_error
  end
end
