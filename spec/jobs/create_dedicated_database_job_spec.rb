# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreateDedicatedDatabaseJob, type: :job do
  let(:server) { create(:server) }
  let(:user)   { create(:user) }
  let(:app)    { create(:app_record, creator: user, server: server) }

  # mongodb is the example engine here — the job's happy-path/rollback
  # logic is engine-agnostic (mysql was the original example before
  # dedicated mysql creation was retired; see database_service.rb
  # RETIRED_TYPES).
  let(:dedicated) do
    create(
      :database_service, server: server, service_type: "mongodb",
      name: "#{app.name}-mongo-dedicated", tier_name: "basic",
      shared: false, status: :upgrading_provisioning, creator: user
    )
  end

  before do
    allow(Apps::Restarter).to receive(:restart)
  end

  # Link the AppDatabase row the way the box-creation controller does
  # before enqueueing.
  def link_app!
    AppDatabase.create!(app_record: app, database_service: dedicated, alias_name: "DATABASE")
  end

  def stub_create_op!
    op = build_stubbed(:service_op, status: :succeeded)
    allow(Services::Ops).to receive(:issue_and_wait!)
      .with(service: dedicated, kind: "service.create",
            params: hash_including(:service_type, :image, :admin_pass, :memory_mb, :max_connections, :network, :volume_path))
      .and_return(op)
  end

  describe "happy path" do
    before do
      link_app!
      stub_create_op!
    end

    it "provisions via a service.create op, cuts over, marks running, and sets DATABASE_URL" do
      described_class.new.perform(dedicated.id)

      expect(dedicated.reload.status).to eq("running")
      expect(dedicated.wokkud_managed).to be(true)
      expect(dedicated.dsn).to be_present
      # cp env truth (B6): the DSN lands as an EnvVar row; the dokku
      # mirror died with the flip. The DSN host resolves via the
      # wokku-services overlay every app task runs on — no dokku network
      # attach step remains.
      expect(app.env_vars.find_by(key: "DATABASE_URL")&.value).to eq(dedicated.dsn)
      expect(Apps::Restarter).to have_received(:restart).with(app)
    end

    it "logs an Activity for the created dedicated DB" do
      expect { described_class.new.perform(dedicated.id) }
        .to change(Activity, :count).by(1)

      activity = Activity.last
      expect(activity.action).to eq("addons.dedicated_db.created")
      expect(activity.metadata["engine"]).to eq("mongodb")
    end

    it "builds the DSN on the engine's real database name (mongo needs authSource=admin)" do
      described_class.new.perform(dedicated.id)
      expect(dedicated.reload.dsn).to end_with("/#{dedicated.dedicated_db_name}?authSource=admin")
    end
  end

  describe "postgres and redis (fresh-create when the app has no shared tenant)" do
    def fresh(engine)
      create(:database_service, server: server, service_type: engine, name: "#{app.name}-#{engine}-dedicated",
             tier_name: "basic", shared: false, status: :upgrading_provisioning, creator: user)
        .tap { |db| AppDatabase.create!(app_record: app, database_service: db, alias_name: engine.upcase) }
    end

    before do
      allow(Services::Ops).to receive(:issue_and_wait!).and_return(build_stubbed(:service_op, status: :succeeded))
    end

    it "creates postgres with its application database and points DATABASE_URL at it" do
      pg = fresh("postgres")
      described_class.new.perform(pg.id)

      expect(Services::Ops).to have_received(:issue_and_wait!)
        .with(service: pg, kind: "service.create", params: hash_including(image: "postgres:16", database: pg.dedicated_db_name))
      env = app.reload.runtime_env
      expect(env["DATABASE_URL"]).to eq(pg.reload.dsn)
      expect(env["POSTGRES_URL"]).to eq(pg.dsn)
      expect(pg.dsn).to start_with("postgres://postgres:").and end_with("/#{pg.dedicated_db_name}")
      expect(pg.status).to eq("running")
    end

    it "creates redis and points REDIS_URL at it" do
      rd = fresh("redis")
      described_class.new.perform(rd.id)
      expect(app.reload.runtime_env["REDIS_URL"]).to eq(rd.reload.dsn)
      expect(rd.dsn).to start_with("redis://:")
    end

    it "unsets the env it wrote when a later step fails" do
      pg = fresh("postgres")
      allow(Sentry).to receive(:capture_exception)
      allow(Apps::Restarter).to receive(:restart).and_raise(Lifecycle::Ops::Timeout, "converge boom")

      expect { described_class.new.perform(pg.id) }.to raise_error(Lifecycle::Ops::Timeout)
      expect(app.reload.env_vars.pluck(:key)).not_to include("DATABASE_URL", "POSTGRES_URL")
      expect(DatabaseService.exists?(pg.id)).to be(false)
    end
  end

  describe "guard: unsupported engine" do
    it "raises KeyError for an engine with no primary env key" do
      mc = create(:database_service, server: server, service_type: "memcached",
                  name: "#{app.name}-mc", status: :upgrading_provisioning, creator: user)
      AppDatabase.create!(app_record: app, database_service: mc, alias_name: "MEMCACHED")
      expect { described_class.new.perform(mc.id) }.to raise_error(KeyError)
    end
  end

  describe "guard: no app linked" do
    it "raises ProvisioningFailed when no AppDatabase links the dedicated row" do
      expect { described_class.new.perform(dedicated.id) }
        .to raise_error(UpgradeError::ProvisioningFailed, /no app linked/)
    end
  end

  describe "rollback paths" do
    before do
      link_app!
      allow(Sentry).to receive(:capture_exception)
      allow(Services::Ops).to receive(:issue_and_wait!)
        .with(service: dedicated, kind: "service.create", params: anything)
        .and_raise(Services::Ops::Failed.new(build_stubbed(:service_op, status: :failed, error: "create boom")))
    end

    context "when provisioning fails" do
      before do
        allow(Services::Ops).to receive(:issue_and_wait!)
          .with(service: dedicated, kind: "service.destroy", params: { force: true })
          .and_return(build_stubbed(:service_op, status: :succeeded))
      end

      it "tears down via a service.destroy op, destroys the row, reports to Sentry, and re-raises" do
        expect { described_class.new.perform(dedicated.id) }
          .to raise_error(Services::Ops::Failed)

        expect(Services::Ops).to have_received(:issue_and_wait!)
          .with(service: dedicated, kind: "service.destroy", params: { force: true })
        expect(DatabaseService.exists?(dedicated.id)).to be(false)
        expect(Sentry).to have_received(:capture_exception)
      end
    end

    context "when the teardown op during rollback also fails" do
      before do
        allow(Services::Ops).to receive(:issue_and_wait!)
          .with(service: dedicated, kind: "service.destroy", params: { force: true })
          .and_raise(Services::Ops::Timeout, "destroy boom")
      end

      it "still destroys the row and re-raises the original error" do
        expect { described_class.new.perform(dedicated.id) }
          .to raise_error(Services::Ops::Failed)
        expect(DatabaseService.exists?(dedicated.id)).to be(false)
      end
    end
  end

  it "sizes the container from a builder-shaped row, not its tier" do
    link_app!
    dedicated.update_columns(cpu: 0.5, memory_mb: 1024, disk_gb: 20)
    expect(Services::Ops).to receive(:issue_and_wait!)
      .with(service: dedicated, kind: "service.create",
            params: hash_including(memory_mb: 1024, cpu: 0.5, max_connections: 80))
      .and_return(build_stubbed(:service_op, status: :succeeded))
    described_class.new.perform(dedicated.id)
  end
end
