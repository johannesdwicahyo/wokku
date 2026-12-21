# frozen_string_literal: true

require "rails_helper"

RSpec.describe DatabaseStatsSchedulerJob, type: :job do
  it "enqueues one collector per running postgres/redis service, in one bulk call" do
    running = create(:database_service, service_type: "postgres", status: :running)
    create(:database_service, service_type: "postgres", status: :stopped)
    allow(ActiveJob).to receive(:perform_all_later).and_call_original
    expect { described_class.perform_now }
      .to have_enqueued_job(DatabaseStatsCollectorJob).with(running.id).exactly(:once)
    expect(ActiveJob).to have_received(:perform_all_later).once
  end
end
