require "rails_helper"

RSpec.describe HealthCheckDeathFallbackJob, type: :job do
  let(:app) { create(:app_record, status: :running, health_check_mode: "auto") }

  before do
    app.server.update_columns(auto_healthchecks_enabled: true)
    allow(Apps::HealthCheckFallback).to receive(:call)
    allow(Lifecycle::Ops).to receive(:converge!)
  end

  it "falls back and restarts a running auto app that never passed" do
    described_class.perform_now(app.id)
    expect(Apps::HealthCheckFallback).to have_received(:call).with(app, reason: "stopped answering its health check")
    expect(Lifecycle::Ops).to have_received(:converge!).with(app, restart: true)
  end

  # The status reconciler can mark the app crashed before the kill lands
  # (2026-12-19: a non-HTTP first deploy crash-looped with no fallback).
  it "falls back for an app already marked crashed" do
    app.update!(status: :crashed)
    described_class.perform_now(app.id)
    expect(Apps::HealthCheckFallback).to have_received(:call)
    expect(Lifecycle::Ops).to have_received(:converge!).with(app, restart: true)
  end

  {
    "the app is asleep" => { status: :sleeping },
    "the app was stopped" => { status: :stopped },
    "the check is not auto" => { health_check_mode: "path", health_check_path: "/up" },
    "the check passed before" => { health_check_passed_at: 1.day.ago },
    "the app was already fallen back" => { health_check_fallback_at: 1.day.ago }
  }.each do |why, attrs|
    it "does nothing when #{why}" do
      app.update!(attrs)
      described_class.perform_now(app.id)
      expect(Apps::HealthCheckFallback).not_to have_received(:call)
      expect(Lifecycle::Ops).not_to have_received(:converge!)
    end
  end

  it "does nothing while a lifecycle op is live (a rollout owns the outcome)" do
    create(:lifecycle_op, app_record: app, server: app.server, status: :claimed)
    described_class.perform_now(app.id)
    expect(Apps::HealthCheckFallback).not_to have_received(:call)
  end

  it "does nothing for a deleted app" do
    expect { described_class.perform_now(-1) }.not_to raise_error
  end
end
