# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppTrafficAlert do
  let(:app) { create(:app_record) }

  it "rejects two open alerts of the same kind for one app" do
    create(:app_traffic_alert, app_record: app, kind: "slow")
    expect { create(:app_traffic_alert, app_record: app, kind: "slow") }
      .to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "allows a closed alert plus an open one" do
    create(:app_traffic_alert, app_record: app, kind: "slow", closed_at: 1.hour.ago)
    expect { create(:app_traffic_alert, app_record: app, kind: "slow") }.not_to raise_error
  end

  it "validates kind" do
    expect(build(:app_traffic_alert, kind: "nope")).not_to be_valid
  end

  it ".open and .open_for find open alerts" do
    a = create(:app_traffic_alert, app_record: app, kind: "errors_high")
    create(:app_traffic_alert, app_record: app, kind: "slow", closed_at: 1.hour.ago)
    expect(described_class.open).to eq([ a ])
    expect(described_class.open_for(app, "errors_high")).to eq(a)
    expect(described_class.open_for(app, "slow")).to be_nil
  end
end
