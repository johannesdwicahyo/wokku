# frozen_string_literal: true

require "rails_helper"

RSpec.describe Apps::Restarter do
  let(:server) { create(:server) }

  it "rotates apps via converge (restart: true forces the Swarm update)" do
    app = create(:app_record, server: server, wokkud_lifecycle: true)
    expect(Lifecycle::Ops).to receive(:converge!).with(app, restart: true)
    expect(Hosts::Ssh).not_to receive(:new)

    described_class.restart(app)
  end

  it "skips a never-deployed app instead of raising (nothing runs; first deploy reads the env)" do
    app = create(:app_record, server: server)
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(Lifecycle::Ops::NotDeployed, "no image for #{app.name}")
    expect(described_class.restart(app)).to be(false)
  end

  it "still raises other converge failures" do
    app = create(:app_record, server: server)
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(Lifecycle::Ops::Timeout, "boom")
    expect { described_class.restart(app) }.to raise_error(Lifecycle::Ops::Timeout)
  end
end
