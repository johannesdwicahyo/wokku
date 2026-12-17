require "rails_helper"

RSpec.describe Server, "auto_healthchecks_enabled" do
  it "is a NOT NULL flag that defaults off" do
    col = described_class.columns_hash["auto_healthchecks_enabled"]
    expect(col.null).to be(false)
    expect(described_class.new.auto_healthchecks_enabled).to be(false)
  end
end
