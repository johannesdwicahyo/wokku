require "rails_helper"

RSpec.describe Wokku::Providers, "#log_retention_days_for" do
  subject(:config) { described_class.new }

  around do |ex|
    saved = ENV.delete("WOKKU_LOG_RETENTION_DAYS")
    ex.run
    saved ? ENV["WOKKU_LOG_RETENTION_DAYS"] = saved : ENV.delete("WOKKU_LOG_RETENTION_DAYS")
  end

  it "defaults to 7" do
    expect(config.log_retention_days_for(nil)).to eq(7)
  end

  it "reads WOKKU_LOG_RETENTION_DAYS" do
    ENV["WOKKU_LOG_RETENTION_DAYS"] = "30"
    expect(config.log_retention_days_for(nil)).to eq(30)
  end

  it "prefers the injected callable" do
    config.log_retention_days = ->(_app) { 3 }
    expect(config.log_retention_days_for(nil)).to eq(3)
  end
end
