require "rails_helper"

RSpec.describe TrafficAlertsJob do
  let(:now) { Time.utc(2026, 12, 16, 12, 1) }
  let(:active) { create(:app_record) }
  let(:stale) { create(:app_record) }
  let(:alerted) { create(:app_record) }

  before do
    travel_to now
    [ 10, 5 ].each do |m|
      create(:request_aggregate, app_record: active, bucket_start: now - 1.minute - m.minutes, count_2xx: 376, error_5xx: 24)
    end
    create(:request_aggregate, app_record: stale, bucket_start: now - 2.hours, count_2xx: 1)
    create(:app_traffic_alert, app_record: alerted, kind: "slow", opened_at: now - 1.hour)
  end

  it "evaluates apps with recent buckets or an open alert, and is idempotent" do
    allow(Traffic::Evaluate).to receive(:call).and_call_original
    allow(Rails.logger).to receive(:info)
    described_class.perform_now
    expect(Traffic::Evaluate).to have_received(:call).with(active, now: now)
    expect(Traffic::Evaluate).to have_received(:call).with(alerted, now: now)
    expect(Traffic::Evaluate).not_to have_received(:call).with(stale, now: anything)
    expect(Rails.logger).to have_received(:info).with("traffic-alert transition: errors_high opened #{active.name}")
    expect { described_class.perform_now }.not_to change(AppTrafficAlert, :count)
  end

  it "keeps going when one app fails" do
    allow(Traffic::Evaluate).to receive(:call).and_call_original
    allow(Traffic::Evaluate).to receive(:call).with(alerted, now: now).and_raise("boom")
    expect { described_class.perform_now }.to change { AppTrafficAlert.open_for(active, "errors_high").present? }.to(true)
  end
end
