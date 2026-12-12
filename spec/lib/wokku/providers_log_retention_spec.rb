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

  describe "bad values fall back to 7 with a warning (one bad value must not 500 a host's logs config)" do
    before { allow(Rails.logger).to receive(:warn) }

    it "for a malformed WOKKU_LOG_RETENTION_DAYS" do
      ENV["WOKKU_LOG_RETENTION_DAYS"] = "thirty"
      expect(config.log_retention_days_for(nil)).to eq(7)
      expect(Rails.logger).to have_received(:warn).with(/retention/)
    end

    [ nil, 0, -3, "x" ].each do |bad|
      it "for a seam returning #{bad.inspect}" do
        config.log_retention_days = ->(_app) { bad }
        expect(config.log_retention_days_for(nil)).to eq(7)
      end
    end

    it "for a raising seam" do
      config.log_retention_days = ->(_app) { raise "plan lookup failed" }
      expect(config.log_retention_days_for(nil)).to eq(7)
      expect(Rails.logger).to have_received(:warn).with(/plan lookup failed/)
    end
  end

  describe "#log_retention_days_for! (strict, for deletion)" do
    it "raises instead of guessing, so pruning never deletes on a bad value" do
      config.log_retention_days = ->(_app) { nil }
      expect { config.log_retention_days_for!(nil) }.to raise_error(TypeError)
      config.log_retention_days = ->(_app) { 0 }
      expect { config.log_retention_days_for!(nil) }.to raise_error(ArgumentError)
    end
  end
end
