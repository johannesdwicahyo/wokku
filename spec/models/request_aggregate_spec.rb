# frozen_string_literal: true

require "rails_helper"

RSpec.describe RequestAggregate do
  describe ".percentile_ms" do
    it "interpolates inside the bucket" do
      v = described_class.percentile_ms([ 0, 0, 0, 0, 10, 0, 0, 0, 0, 0, 0, 0 ], 0.95)
      expect(v).to be_between(50, 100)
    end

    it "returns 10000 when the quantile falls in +Inf" do
      expect(described_class.percentile_ms([ 0 ] * 11 + [ 5 ], 0.95)).to eq(10_000)
    end

    it "returns nil for an empty histogram" do
      expect(described_class.percentile_ms([ 0 ] * 12, 0.95)).to be_nil
      expect(described_class.percentile_ms([], 0.95)).to be_nil
    end
  end

  describe ".merge" do
    it "sums element-wise and pads shorter arrays" do
      expect(described_class.merge([ [ 1, 2, 3 ], [ 1 ] ])).to eq([ 2, 2, 3 ])
      expect(described_class.merge([])).to eq([])
    end
  end

  it "#total_classified sums the four classes" do
    expect(described_class.new(count_2xx: 5, count_3xx: 2, error_4xx: 1, error_5xx: 3).total_classified).to eq(11)
  end
end
