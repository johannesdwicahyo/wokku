require "rails_helper"

RSpec.describe LogDrainPolicy, type: :policy do
  let(:team) { teams(:one) }
  let(:app_record) { app_records(:one) }
  let(:drain) { LogDrain.new(app_record: app_record) }

  def user_with(role)
    u = User.create!(email: "drain-#{role}@example.com", password: "password123456")
    TeamMembership.create!(user: u, team: team, role: role)
    u
  end

  it "lets viewers index but not create or destroy" do
    p = described_class.new(user_with(:viewer), drain)
    expect([ p.index?, p.create?, p.destroy? ]).to eq([ true, false, false ])
  end

  it "lets members and admins do everything" do
    %i[member admin].each do |role|
      p = described_class.new(user_with(role), drain)
      expect([ p.index?, p.create?, p.destroy? ]).to eq([ true, true, true ])
    end
  end

  it "denies outsiders" do
    outsider = User.create!(email: "drain-out@example.com", password: "password123456")
    p = described_class.new(outsider, drain)
    expect([ p.index?, p.create?, p.destroy? ]).to eq([ false, false, false ])
  end
end
