require "rails_helper"

RSpec.describe DatastoreReconcileJob, type: :job do
  let(:server) { create(:server, wokkud_services_enabled: true) }

  def managed(attrs) = create(:database_service, { server: server, wokkud_managed: true }.merge(attrs))

  it "issues service.ensure for a dedicated managed service" do
    db = managed(service_type: "postgres", tier_name: "basic", name: "app-db")
    expect(Services::Ops).to receive(:issue_and_wait!)
      .with(hash_including(service: db, kind: "service.ensure"))
      .and_return(instance_double("ServiceOp", succeeded?: true))
    described_class.perform_now
  end

  it "skips shared tenants (no own container)" do
    parent = managed(service_type: "postgres", tier_name: "shared_host", name: "dokku-shared-postgres")
    tenant = managed(service_type: "postgres", tier_name: "shared_free", name: "app-pg-shared-abc",
                     shared: true, parent_service: parent)
    seen = []
    allow(Services::Ops).to receive(:issue_and_wait!) { |a| seen << a[:service]; instance_double("ServiceOp", succeeded?: true) }
    described_class.perform_now
    expect(seen).to include(parent)
    expect(seen).not_to include(tenant)
  end

  it "sweeps dokku-shared-redis (wokkud has a recreate branch for it now)" do
    redis = managed(service_type: "redis", tier_name: "shared_host", name: "dokku-shared-redis")
    seen = []
    allow(Services::Ops).to receive(:issue_and_wait!) { |a| seen << a[:service]; instance_double("ServiceOp", succeeded?: true) }
    described_class.perform_now
    expect(seen).to include(redis)
  end

  it "sends the shared parent its team networks instead of {}" do
    parent = managed(service_type: "postgres", tier_name: "shared_host", name: "dokku-shared-postgres")
    captured = nil
    allow(Services::Ops).to receive(:issue_and_wait!) do |service:, params:, **|
      captured = params if service == parent
      instance_double("ServiceOp", succeeded?: true)
    end
    described_class.perform_now
    expect(captured).to eq(networks: Networks.for_datastore(parent), network: Networks::LEGACY)
  end

  it "sends a dedicated service its networks" do
    db = managed(service_type: "postgres", tier_name: "basic", name: "net-db")
    captured = nil
    allow(Services::Ops).to receive(:issue_and_wait!) do |params:, **|
      captured = params
      instance_double("ServiceOp", succeeded?: true)
    end
    described_class.perform_now
    expect(captured[:networks]).to eq(Networks.for_datastore(db))
  end

  it "keeps an empty networks list in the stored op params for an orphan with legacy off" do
    managed(service_type: "postgres", tier_name: "basic", name: "orphan-db")
    allow(Networks).to receive(:legacy_attach?).and_return(false)
    allow(Services::Ops).to receive(:issue_and_wait!) do |service:, kind:, params:, **|
      ServiceOp.create!(database_service: service, server: service.server, kind: kind, params: params)
      instance_double("ServiceOp", succeeded?: true)
    end
    described_class.perform_now
    expect(ServiceOp.last.reload.params).to include("networks" => [])
    expect(ServiceOp.last.params).not_to have_key("network")
  end

  describe "#perform(id)" do
    it "issues exactly one ensure for that service" do
      db = managed(service_type: "postgres", tier_name: "basic", name: "one-db")
      managed(service_type: "postgres", tier_name: "basic", name: "other-db")
      allow(Services::Ops).to receive(:issue_and_wait!).and_return(instance_double("ServiceOp", succeeded?: true))
      described_class.perform_now(db.id)
      expect(Services::Ops).to have_received(:issue_and_wait!).once.with(hash_including(service: db))
    end

    it "does nothing for a service that owns no container" do
      parent = managed(service_type: "postgres", tier_name: "shared_host", name: "dokku-shared-postgres")
      tenant = managed(service_type: "postgres", tier_name: "shared_free", name: "t-pg-shared-abc",
                       shared: true, parent_service: parent)
      allow(Services::Ops).to receive(:issue_and_wait!)
      described_class.perform_now(tenant.id)
      expect(Services::Ops).not_to have_received(:issue_and_wait!)
    end
  end

  it "skips engines wokkud can't run instead of raising every sweep" do
    es = managed(service_type: "postgres", tier_name: "basic", name: "old-es")
    es.update_column(:service_type, "elasticsearch")
    seen = []
    allow(Services::Ops).to receive(:issue_and_wait!) { |a| seen << a[:service]; instance_double("ServiceOp", succeeded?: true) }
    expect(Sentry).not_to receive(:capture_exception) if defined?(Sentry)
    described_class.perform_now
    expect(seen).not_to include(es)
  end

  it "ensures dedicated mysql now that wokkud runs it (the Ghost DBs self-heal)" do
    mysql = managed(service_type: "postgres", tier_name: "basic", name: "ghost-mysql")
    mysql.update_column(:service_type, "mysql")
    seen = []
    allow(Services::Ops).to receive(:issue_and_wait!) { |a| seen << a[:service]; instance_double("ServiceOp", succeeded?: true) }
    described_class.perform_now
    expect(seen).to include(mysql)
  end

  it "excludes other shared parents (shared_host that are not dokku-shared-postgres)" do
    memcached_parent = managed(service_type: "memcached", tier_name: "shared_host", name: "dokku-shared-memcached")
    seen = []
    allow(Services::Ops).to receive(:issue_and_wait!) { |a| seen << a[:service]; instance_double("ServiceOp", succeeded?: true) }
    described_class.perform_now
    expect(seen).not_to include(memcached_parent)
  end

  # DatabaseService has no :crashed enum (that is AppRecord's); its failure
  # state is :error. Data-missing = unrecoverable-without-restore -> :error.
  it "reconciles a stale running->error when ensure fails data_dir_missing" do
    db = managed(service_type: "postgres", tier_name: "basic", name: "gone-db", status: :running)
    failed = Services::Ops::Failed.new(instance_double("ServiceOp", error_code: "data_dir_missing", kind: "service.ensure", error: "x"))
    allow(Services::Ops).to receive(:issue_and_wait!).and_raise(failed)
    described_class.perform_now
    expect(db.reload.status).to eq("error")
  end

  # Sentry 5R: when the host's heartbeat is stale, wokkud can't claim the op,
  # so every service times out — one alert per database per sweep.
  it "times out quietly while the host's heartbeat is stale" do
    server.update!(heartbeat_at: 5.minutes.ago)
    managed(service_type: "postgres", tier_name: "basic", name: "down-host-db")
    allow(Services::Ops).to receive(:issue_and_wait!).and_raise(Services::Ops::Timeout, "not finished after 120s")
    expect(Sentry).not_to receive(:capture_exception)
    described_class.perform_now
  end

  it "still reports a timeout while the host's heartbeat is fresh" do
    server.update!(heartbeat_at: Time.current)
    managed(service_type: "postgres", tier_name: "basic", name: "live-host-db")
    allow(Services::Ops).to receive(:issue_and_wait!).and_raise(Services::Ops::Timeout, "not finished after 120s")
    expect(Sentry).to receive(:capture_exception).with(Services::Ops::Timeout, anything)
    described_class.perform_now
  end

  it "does NOT flip status on a transient (non-data-missing) failure" do
    db = managed(service_type: "postgres", tier_name: "basic", name: "flaky-db", status: :running)
    failed = Services::Ops::Failed.new(instance_double("ServiceOp", error_code: "service_ensure_failed", kind: "service.ensure", error: "docker down"))
    allow(Services::Ops).to receive(:issue_and_wait!).and_raise(failed)
    described_class.perform_now
    expect(db.reload.status).to eq("running")
  end

  # Sentry 88: a service deleted mid-sweep left the ensure op's insert with
  # a dangling FK. It's gone, so there is nothing to supervise or report.
  it "skips quietly when the service was deleted mid-sweep" do
    db = managed(service_type: "postgres", tier_name: "basic", name: "gone-db")
    allow(Services::Ops).to receive(:issue_and_wait!) do
      DatabaseService.where(id: db.id).delete_all
      raise ActiveRecord::InvalidForeignKey, "service_ops_database_service_id_fkey"
    end
    expect(Sentry).not_to receive(:capture_exception) if defined?(Sentry)
    expect { described_class.perform_now }.not_to raise_error
  end

  it "still reports an FK error for a service that still exists" do
    managed(service_type: "postgres", tier_name: "basic", name: "fk-db")
    allow(Services::Ops).to receive(:issue_and_wait!).and_raise(ActiveRecord::InvalidForeignKey, "other_fkey")
    expect(Sentry).to receive(:capture_exception).with(ActiveRecord::InvalidForeignKey, anything) if defined?(Sentry)
    described_class.perform_now
  end

  it "reconciles a stale non-running->running on success" do
    db = managed(service_type: "postgres", tier_name: "basic", name: "back-db", status: :error)
    allow(Services::Ops).to receive(:issue_and_wait!).and_return(instance_double("ServiceOp", succeeded?: true))
    described_class.perform_now
    expect(db.reload.status).to eq("running")
  end

  # Credential boundary (databasement): ensure recreates a dedicated service
  # from its intact data dir only — admin_pass must always be issued empty,
  # never a real password, so this supervision loop never reads/stores/logs
  # a credential.
  it "issues an empty admin_pass for a dedicated service (credential boundary)" do
    db = managed(service_type: "postgres", tier_name: "basic", name: "app-db")
    captured_params = nil
    allow(Services::Ops).to receive(:issue_and_wait!) do |**kwargs|
      captured_params = kwargs[:params]
      instance_double("ServiceOp", succeeded?: true)
    end
    described_class.perform_now
    expect(captured_params[:admin_pass]).to eq("")
  end

  # Operator-visible heal trail: a recreate (container gone, rebuilt on
  # intact data — the shared-parent incident) must leave a log line +
  # Sentry breadcrumb, or a crash-loop is invisible.
  it "logs and breadcrumbs a recreate when service.ensure reports action=recreated" do
    managed(service_type: "postgres", tier_name: "basic", name: "recreated-db")
    allow(Services::Ops).to receive(:issue_and_wait!)
      .and_return(instance_double("ServiceOp", succeeded?: true, result: { "action" => "recreated" }))
    expect(Rails.logger).to receive(:warn).with(/recreated recreated-db/)
    expect(Sentry).to receive(:capture_message).with(/recreated-db/, level: :info)
    described_class.perform_now
  end

  it "does NOT log a recreate when service.ensure reports action=none" do
    managed(service_type: "postgres", tier_name: "basic", name: "steady-db")
    allow(Services::Ops).to receive(:issue_and_wait!)
      .and_return(instance_double("ServiceOp", succeeded?: true, result: { "action" => "none" }))
    expect(Rails.logger).not_to receive(:warn)
    expect(Sentry).not_to receive(:capture_message)
    described_class.perform_now
  end

  it "one failing service does not abort the sweep" do
    bad = managed(service_type: "postgres", tier_name: "basic", name: "bad-db")
    good = managed(service_type: "postgres", tier_name: "basic", name: "good-db")
    allow(Services::Ops).to receive(:issue_and_wait!) do |a|
      raise Services::Ops::Timeout, "t" if a[:service] == bad
      instance_double("ServiceOp", succeeded?: true)
    end
    expect { described_class.perform_now }.not_to raise_error
    expect(Services::Ops).to have_received(:issue_and_wait!).with(hash_including(service: good))
  end
end
