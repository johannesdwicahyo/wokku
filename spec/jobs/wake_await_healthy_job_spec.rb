# frozen_string_literal: true

require "rails_helper"

RSpec.describe WakeAwaitHealthyJob, type: :job do
  let(:app) { app_records(:one) }
  let(:woke) { 1.minute.ago.floor(6) } # DB keeps microseconds; Linux clocks have nanoseconds
  let(:deadline) { (woke + 180.seconds).iso8601 }
  let(:web) { { "process" => "web", "state" => "running" } }

  before do
    app.dyno_allocations.create!(process_type: "web", count: 1, dyno_tier: create(:dyno_tier, sleeps: true))
    app.update!(status: :sleeping, woke_at: woke, health_check_mode: "auto", health_check_passed_at: nil,
                health_check_fallback_at: nil, live_containers: [ web ], live_containers_at: Time.current)
    app.server.update_columns(auto_healthchecks_enabled: true)
  end

  it "routes once a fresh heartbeat shows the web task running, scheduling nothing" do
    expect { described_class.perform_now(app.id, deadline) }.not_to have_enqueued_job(described_class)
    expect(app.reload).to be_running
  end

  it "ignores a stale snapshot taken before woke_at" do
    app.update!(live_containers_at: woke - 1.minute)
    expect { described_class.perform_now(app.id, deadline) }.to have_enqueued_job(described_class).with(app.id, deadline)
    expect(app.reload).to be_sleeping
  end

  it "re-enqueues while the task is still starting" do
    app.update!(live_containers: [ web.merge("state" => "starting") ])
    expect { described_class.perform_now(app.id, deadline) }.to have_enqueued_job(described_class).with(app.id, deadline)
    expect(app.reload).to be_sleeping
  end

  it "at the deadline routes anyway and schedules the final check when not passed" do
    app.update!(live_containers: [ web.merge("state" => "starting") ])
    expect { described_class.perform_now(app.id, 1.second.ago.iso8601) }
      .to have_enqueued_job(described_class).with(app.id, anything, String).at(woke + 420.seconds)
    expect(app.reload).to be_running
  end

  it "at the deadline schedules no final check on a host whose checks are off" do
    app.server.update_columns(auto_healthchecks_enabled: false)
    app.update!(live_containers: [ web.merge("state" => "starting") ])
    expect { described_class.perform_now(app.id, 1.second.ago.iso8601) }.not_to have_enqueued_job(described_class)
    expect(app.reload).to be_running
  end

  it "at the deadline schedules no final check when the check already passed" do
    app.update!(live_containers: [], health_check_passed_at: Time.current)
    expect { described_class.perform_now(app.id, 1.second.ago.iso8601) }.not_to have_enqueued_job(described_class)
    expect(app.reload).to be_running
  end

  describe "final check" do
    let(:stamp) { woke.iso8601(6) }

    before { app.update!(status: :running, woke_at: woke) }

    it "falls back and restarts when still running from the same wake and not passed" do
      expect(Apps::HealthCheckFallback).to receive(:call).with(have_attributes(id: app.id), reason: /7 minutes/)
      expect(Lifecycle::Ops).to receive(:converge!).with(have_attributes(id: app.id), restart: true)
      described_class.perform_now(app.id, deadline, stamp)
    end

    {
      "passed" => { health_check_passed_at: Time.current },
      "off" => { health_check_mode: "off" },
      "already fallen back" => { health_check_fallback_at: Time.current },
      "suspended/sleeping" => { status: :sleeping },
      "stopped" => { status: :stopped },
      "woken again since" => { woke_at: Time.current }
    }.each do |label, attrs|
      it "no-ops when #{label}" do
        app.update!(attrs)
        expect(Apps::HealthCheckFallback).not_to receive(:call)
        expect(Lifecycle::Ops).not_to receive(:converge!)
        described_class.perform_now(app.id, deadline, stamp)
      end
    end
  end

  it "no-ops when the app is no longer sleeping" do
    app.update!(status: :running)
    expect { described_class.perform_now(app.id, deadline) }.not_to have_enqueued_job(described_class)
  end

  it "no-ops for a missing app" do
    expect { described_class.perform_now("00000000-0000-7000-8000-000000000000", deadline) }.not_to raise_error
  end
end
