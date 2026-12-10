require "rails_helper"

RSpec.describe ApplyResourcesJob do
  let(:app) { create(:app_record, pending_action: "resize") }

  it "converges (rolling only changed processes) and clears the pending flag" do
    # No forced restart: wokkud rolls only the services whose spec (incl.
    # resources) changed, so resizing web never bounces the worker (1.10).
    expect(Lifecycle::Ops).to receive(:converge!).with(app)
    described_class.perform_now(app.id)
    expect(app.reload.pending_action).to be_nil
  end

  it "re-enqueues on Busy without toasting or clearing the pending flag" do
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(Lifecycle::Ops::Busy, app)
    expect_any_instance_of(AppRecord).not_to receive(:broadcast_action_toast)
    expect { described_class.perform_now(app.id) }.to have_enqueued_job(described_class).with(app.id)
    expect(app.reload.pending_action).to eq("resize")
  end

  it "clears the pending flag once Busy retries are exhausted" do
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(Lifecycle::Ops::Busy, app)
    job = described_class.new(app.id)
    job.exception_executions = { "[Lifecycle::Ops::Busy]" => 4 }
    job.perform_now
    expect(app.reload.pending_action).to be_nil
  end

  it "no-ops on a deleted app" do
    expect { described_class.perform_now(SecureRandom.uuid) }.not_to raise_error
  end

  it "clears the flag and toasts an error on an unexpected error (I9)" do
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(ArgumentError, "no image")
    expect_any_instance_of(AppRecord).to receive(:broadcast_action_toast).with(level: "error", message: /no image/)
    expect { described_class.perform_now(app.id) }.not_to raise_error
    expect(app.reload.pending_action).to be_nil
  end

  it "converges silently (no toast, flag untouched) when not a resize" do
    app.update!(pending_action: nil)
    expect(Lifecycle::Ops).to receive(:converge!).with(app)
    expect_any_instance_of(AppRecord).not_to receive(:broadcast_action_toast)
    described_class.perform_now(app.id)
  end

  it "logs a failed silent converge without toasting" do
    app.update!(pending_action: nil)
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(ArgumentError, "no image")
    expect_any_instance_of(AppRecord).not_to receive(:broadcast_action_toast)
    expect { described_class.perform_now(app.id) }.not_to raise_error
  end

  %i[sleeping stopped].each do |state|
    it "converges a #{state} app on the stop formation without starting it" do
      allow(app).to receive(:stopped?).and_return(state == :stopped)
      allow(app).to receive(:sleeping?).and_return(state == :sleeping)
      allow(AppRecord).to receive(:find_by).with(id: app.id).and_return(app)
      allow(Lifecycle::Ops).to receive(:stop_formation).with(app).and_return({ "web" => 0 })
      expect(Lifecycle::Ops).to receive(:converge!).with(app, formation: { "web" => 0 }, allow_empty: true)
      described_class.perform_now(app.id)
    end
  end

  it "converges a running app with no idle options" do
    expect(Lifecycle::Ops).to receive(:converge!).with(app)
    described_class.perform_now(app.id)
  end
end
