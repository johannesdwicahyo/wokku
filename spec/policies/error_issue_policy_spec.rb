# frozen_string_literal: true

require "rails_helper"

RSpec.describe ErrorIssuePolicy do
  let(:team) { create(:team) }
  let(:app) { create(:app_record, team: team) }
  let(:issue) { create(:error_issue, app_record: app) }

  def user_with(role)
    create(:user).tap { |u| create(:team_membership, team: team, user: u, role: role) if role }
  end

  it "lets viewers read but not update" do
    p = described_class.new(user_with(:viewer), issue)
    expect([ p.index?, p.show?, p.update? ]).to eq([ true, true, false ])
  end

  it "lets members and admins update" do
    expect(described_class.new(user_with(:member), issue).update?).to be(true)
    expect(described_class.new(user_with(:admin), issue).update?).to be(true)
  end

  it "denies non-members everything" do
    p = described_class.new(user_with(nil), issue)
    expect([ p.index?, p.show?, p.update? ]).to eq([ false, false, false ])
  end
end
