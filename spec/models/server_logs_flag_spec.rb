require "rails_helper"

RSpec.describe Server, "wokkud_logs_enabled" do
  it "defaults to false" do
    expect(described_class.new.wokkud_logs_enabled).to be(false)
  end
end
