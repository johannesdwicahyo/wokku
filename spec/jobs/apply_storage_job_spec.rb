# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplyStorageJob do
  let(:app) { create(:app_record, name: "jobapp") }

  before { allow(Lifecycle::Ops).to receive(:converge!) }

  it "converges a running app with its current formation" do
    described_class.perform_now(app.id)
    expect(Lifecycle::Ops).to have_received(:converge!).with(app, image_ref: nil)
  end

  %w[stopped sleeping].each do |status|
    it "never starts a #{status} app (idle formation)" do
      app.update!(status: status)
      described_class.perform_now(app.id)
      expect(Lifecycle::Ops).to have_received(:converge!)
        .with(app, image_ref: nil, formation: Lifecycle::Ops.stop_formation(app), allow_empty: true)
    end
  end

  it "re-runs detection on the current image when asked" do
    allow(Lifecycle::Ops).to receive(:current_image_ref).with(app).and_return("reg/jobapp:7")
    described_class.perform_now(app.id, detect: true)
    expect(Lifecycle::Ops).to have_received(:converge!).with(app, image_ref: "reg/jobapp:7")
  end

  it "reports a failed converge and never raises" do
    err = Lifecycle::Ops::Timeout.new("slow")
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(err)
    allow(Sentry).to receive(:capture_exception)
    expect { described_class.perform_now(app.id) }.not_to raise_error
    expect(Sentry).to have_received(:capture_exception).with(err, extra: hash_including(app_id: app.id))
  end

  it "skips a never-deployed app quietly: the folders apply on its first deploy" do
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(Lifecycle::Ops::NotDeployed, "no image for jobapp")
    allow(Sentry).to receive(:capture_exception)
    expect { described_class.perform_now(app.id) }.not_to raise_error
    expect(Sentry).not_to have_received(:capture_exception)
  end

  it "is a no-op for a deleted app" do
    described_class.perform_now(SecureRandom.uuid)
    expect(Lifecycle::Ops).not_to have_received(:converge!)
  end
end
