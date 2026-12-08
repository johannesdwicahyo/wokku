require "rails_helper"

RSpec.describe RestoreCopyJob do
  let(:user)   { create(:user) }
  let(:server) { create(:server) }
  let(:app)    { create(:app_record, creator: user, server: server) }
  let(:source) { create(:database_service, server: server, status: :running, wokkud_managed: true) }
  let(:ssh)    { instance_double(Hosts::Ssh, run_raw: "postgres:16.3\n") }
  let(:ops_log) { [] }
  let(:succeeded_op) { build_stubbed(:service_op, status: :succeeded) }
  let(:backup) do
    create(:backup, database_service: source,
                    backup_destination: create(:backup_destination, server: server))
  end
  let(:copy) do
    create(:database_service, server: server, status: :creating, tier_name: "basic",
                              creator: user, restore_copy_source_id: source.id)
  end

  before do
    AppDatabase.create!(app_record: app, database_service: source, alias_name: "DATABASE")
    app.env_vars.create!(key: "DATABASE_URL", value: "postgres://u:p@src:5432/d")
    allow(Hosts::Ssh).to receive(:new).and_return(ssh)
    allow(Services::Ops).to receive(:issue_and_wait!) do |service:, kind:, params:, timeout: nil|
      ops_log << { service: service, kind: kind, params: params, timeout: timeout }
      succeeded_op
    end
    allow_any_instance_of(BackupDestination).to receive(:s3_presigned_url).and_return("https://signed")
  end

  def run = described_class.new.perform(copy.id, backup.id, user.id)

  it "provisions from the source's image, imports without replace (own 1800 s waits), and exposes RESTORED_DATABASE_URL only" do
    run

    expect(ssh).to have_received(:run_raw).with(a_string_including("docker inspect", source.container_name), timeout: 30)
    create_op, import_op = ops_log.first(2)
    expect(create_op).to include(kind: "service.create")
    expect(create_op[:params][:image]).to eq("postgres:16.3")
    expect(import_op).to include(kind: "service.import")
    expect(import_op[:params]).to include(replace: false)
    expect([ create_op[:timeout], import_op[:timeout] ]).to eq([ 1800, 1800 ])
    expect(app.env_vars.find_by(key: "RESTORED_DATABASE_URL").value).to eq(copy.reload.dsn)
    expect(app.env_vars.find_by(key: "DATABASE_URL").value).to eq("postgres://u:p@src:5432/d")
    expect(app.app_databases.find_by(alias_name: "RESTORED").database_service).to eq(copy)
    expect(copy.status).to eq("running")
    expect(copy.restore_copy_expires_at).to be_within(1.minute).of(24.hours.from_now)
    expect(Activity.where(action: "database.restore_copy_ready").count).to eq(1)
  end

  it "inspects the PARENT's container for a shared-tenant source" do
    parent = create(:database_service, server: server, name: "dokku-shared-postgres",
                                       tier_name: "shared_host", status: :running, wokkud_managed: true)
    source.update!(parent_service: parent, shared: true, shared_db_name: "t", shared_role_name: "t",
                   tier_name: DatabaseProvisioner::SHARED_TIER)
    run
    expect(ssh).to have_received(:run_raw).with(a_string_including(parent.container_name), timeout: 30)
  end

  context "when the import fails" do
    before do
      allow(Services::Ops).to receive(:issue_and_wait!) do |service:, kind:, params:|
        ops_log << { service: service, kind: kind, params: params }
        raise Services::Ops::Failed.new(build_stubbed(:service_op, status: :failed)) if kind == "service.import"
        succeeded_op
      end
      allow(Sentry).to receive(:capture_exception)
    end

    it "tears the copy down, logs the fixed failure text, and frees the source for a retry" do
      copy_id = copy.id
      expect { run }.not_to raise_error

      expect(ops_log.last).to include(kind: "service.destroy", params: { force: true })
      expect(DatabaseService.find_by(id: copy_id)).to be_nil
      expect(app.env_vars.find_by(key: "RESTORED_DATABASE_URL")).to be_nil
      expect(Sentry).to have_received(:capture_exception)
      failed = Activity.find_by(action: "database.restore_copy_failed")
      expect(failed.metadata["error"]).to eq("The restore did not complete. Retry, or contact support.")
      expect { RestoreCopies::Creator.start!(backup, user: user) }.not_to raise_error
    end
  end

  context "when a step after the env write fails" do
    before do
      allow(Activity).to receive(:log).and_call_original
      allow(Activity).to receive(:log).with(hash_including(action: "database.restore_copy_ready")).and_raise("boom")
      allow(Sentry).to receive(:capture_exception)
    end

    it "removes this copy's RESTORED_DATABASE_URL" do
      run
      expect(app.env_vars.find_by(key: "RESTORED_DATABASE_URL")).to be_nil
    end

    it "keeps a RESTORED_DATABASE_URL holding a different value" do
      allow(Apps::EnvWriter).to receive(:set).and_wrap_original do |m, a, vars|
        m.call(a, vars)
        a.env_vars.find_by(key: "RESTORED_DATABASE_URL").update!(value: "postgres://other:x@h:5432/d")
      end
      run
      expect(app.env_vars.find_by(key: "RESTORED_DATABASE_URL").value).to eq("postgres://other:x@h:5432/d")
    end
  end

  context "when the cleanup's service.destroy times out" do
    before do
      allow(Services::Ops).to receive(:issue_and_wait!) do |service:, kind:, params:, timeout: nil|
        raise Services::Ops::Failed.new(build_stubbed(:service_op, status: :failed)) if kind == "service.import"
        raise Services::Ops::Timeout, "slow" if kind == "service.destroy"
        succeeded_op
      end
      allow(Sentry).to receive(:capture_exception)
    end

    it "keeps the row as error with no expiry for the sweep, unsets the env, logs the failure" do
      run
      copy.reload
      expect(copy.status).to eq("error")
      expect(copy.restore_copy_expires_at).to be_nil
      expect(app.env_vars.find_by(key: "RESTORED_DATABASE_URL")).to be_nil
      expect(Activity.where(action: "database.restore_copy_failed").count).to eq(1)
    end
  end
end
