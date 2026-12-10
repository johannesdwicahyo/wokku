require "rails_helper"

RSpec.describe Networks do
  def legacy(value)
    env = value.nil? ? ENV.to_h.except("WOKKU_NETWORK_LEGACY_ATTACH") : ENV.to_h.merge("WOKKU_NETWORK_LEGACY_ATTACH" => value)
    stub_const("ENV", env)
  end

  let(:server) { create(:server) }
  let(:team_a) { create(:team) }
  let(:team_b) { create(:team) }
  let(:team_c) { create(:team) }

  def net(team) = "wokku-team-#{team.id}"

  it "names a team network with the full UUID" do
    expect(described_class.for_team(team_a)).to eq("wokku-team-#{team_a.id}")
    expect(described_class.for_team(team_a)).to include(team_a.id)
  end

  it "includes the dokku-shared-redis parent among shared parent names" do
    expect(described_class::SHARED_PARENT_NAMES).to include("dokku-shared-redis", "dokku-shared-postgres")
  end

  describe ".for_app" do
    let(:app) { create(:app_record, server: server, team: team_a) }

    it "adds the legacy network when the flag is unset" do
      legacy(nil)
      expect(described_class.for_app(app)).to eq([ net(team_a), "wokku-services" ].sort)
    end

    it "is only the team network when legacy is 0" do
      legacy("0")
      expect(described_class.for_app(app)).to eq([ net(team_a) ])
    end
  end

  describe ".for_datastore" do
    before { legacy("0") }

    it "covers every linked app team and the billing team of a dedicated db" do
      db = create(:database_service, server: server, service_type: "postgres", status: :running)
      create(:app_database, app_record: create(:app_record, server: server, team: team_a), database_service: db)
      create(:app_database, app_record: create(:app_record, server: server, team: team_b), database_service: db)
      expect(described_class.for_datastore(db)).to eq([ net(team_a), net(team_b) ].sort)
    end

    it "covers the tenants' teams for a shared parent, skipping errored children" do
      parent = create(:database_service, server: server, name: "dokku-shared-postgres",
                      service_type: "postgres", tier_name: "shared_host", shared: false, status: :running)
      [ team_a, team_c ].each do |t|
        child = create(:database_service, server: server, service_type: "postgres", shared: true,
                       parent_service: parent, status: :running)
        create(:app_database, app_record: create(:app_record, server: server, team: t), database_service: child)
      end
      bad = create(:database_service, server: server, service_type: "postgres", shared: true,
                   parent_service: parent, status: :error)
      create(:app_database, app_record: create(:app_record, server: server, team: team_b), database_service: bad)
      expect(described_class.for_datastore(parent)).to eq([ net(team_a), net(team_c) ].sort)
    end

    it "returns [] and never raises for an orphan datastore" do
      db = create(:database_service, server: server, service_type: "postgres", status: :running)
      expect(described_class.for_datastore(db)).to eq([])
    end

    it "appends the legacy network when on" do
      legacy(nil)
      db = create(:database_service, server: server, service_type: "postgres", status: :running)
      expect(described_class.for_datastore(db)).to eq([ "wokku-services" ])
    end
  end

  describe "running networks of linked apps (legacy off)" do
    before { legacy("0") }

    let(:db) { create(:database_service, server: server, service_type: "postgres", status: :running) }
    let(:app) { create(:app_record, server: server, team: team_b) }

    def converge(app, nets, status: :succeeded, at: Time.current)
      create(:lifecycle_op, app_record: app, server: server, kind: "stack.converge", status: status,
                            params: { "networks" => nets }, created_at: at)
    end

    before { create(:app_database, app_record: app, database_service: db) }

    it "keeps the old team network while the app still runs on it" do
      converge(app, [ net(team_a) ])
      expect(described_class.for_datastore(db)).to eq([ net(team_a), net(team_b) ].sort)
    end

    it "drops it after a newer succeeded converge carries only the new team" do
      converge(app, [ net(team_a) ], at: 2.minutes.ago)
      converge(app, [ net(team_b) ], at: 1.minute.ago)
      expect(described_class.for_datastore(db)).to eq([ net(team_b) ])
    end

    it "ignores failed converges" do
      converge(app, [ net(team_a) ], status: :failed)
      expect(described_class.for_datastore(db)).to eq([ net(team_b) ])
    end

    it "ignores the legacy network in the converge params" do
      converge(app, [ net(team_b), "wokku-services" ])
      expect(described_class.for_datastore(db)).to eq([ net(team_b) ])
    end

    it "holds for a shared parent through a tenant's app" do
      parent = create(:database_service, server: server, name: "dokku-shared-postgres",
                      service_type: "postgres", tier_name: "shared_host", shared: false, status: :running)
      child = create(:database_service, server: server, service_type: "postgres", shared: true,
                     parent_service: parent, status: :running)
      create(:app_database, app_record: app, database_service: child)
      converge(app, [ net(team_a) ])
      expect(described_class.for_datastore(parent)).to eq([ net(team_a), net(team_b) ].sort)
    end
  end
end
