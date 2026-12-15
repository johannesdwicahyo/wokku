require "rails_helper"

RSpec.describe Wokku::Providers, "#error_limits_for" do
  subject(:config) { described_class.new }

  let(:env_keys) { %w[WOKKU_ERRORS_MONTHLY_EVENTS WOKKU_ERRORS_PER_SECOND WOKKU_ERRORS_BURST WOKKU_ERRORS_RETENTION_DAYS WOKKU_ERRORS_EMAILS_PER_DAY] }

  around do |ex|
    saved = ENV.to_h.slice(*env_keys)
    env_keys.each { |k| ENV.delete(k) }
    ex.run
    env_keys.each { |k| ENV.delete(k) }
    saved.each { |k, v| ENV[k] = v }
  end

  it "has the documented defaults" do
    expect(config.error_limits_for(nil)).to eq(monthly_events: 50_000, per_second: 10, burst: 50, retention_days: 30, emails_per_day: 10)
  end

  it "reads env overrides" do
    ENV["WOKKU_ERRORS_MONTHLY_EVENTS"] = "1000"
    ENV["WOKKU_ERRORS_EMAILS_PER_DAY"] = "2"
    expect(config.error_limits_for(nil)).to include(monthly_events: 1000, emails_per_day: 2, per_second: 10)
  end

  it "prefers the injected callable, merged over the defaults" do
    config.error_limits = ->(_app) { { monthly_events: 5 } }
    expect(config.error_limits_for(nil)).to include(monthly_events: 5, burst: 50)
  end
end
