require "rails_helper"

RSpec.describe LogBlock do
  it "has a valid factory" do
    expect(build(:log_block)).to be_valid
  end

  it "rejects a duplicate block from the same server/app/start/sha" do
    a = create(:log_block)
    dup = a.dup
    expect { dup.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "is removed with its app" do
    block = create(:log_block)
    expect { block.app_record.destroy }.to change(described_class, :count).by(-1)
  end
end
