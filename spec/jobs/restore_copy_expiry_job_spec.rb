require "rails_helper"

RSpec.describe RestoreCopyExpiryJob do
  let(:user)   { create(:user) }
  let(:server) { create(:server) }
  let(:app)    { create(:app_record, creator: user, server: server) }
  let(:source) { create(:database_service, server: server, status: :running, wokkud_managed: true) }
  let(:ops_log) { [] }

  before do
    allow(Services::Ops).to receive(:issue_and_wait!) do |service:, kind:, params:, timeout: nil|
      ops_log << { service: service, kind: kind }
      build_stubbed(:service_op, status: :succeeded)
    end
    allow(Sentry).to receive(:capture_exception)
  end

  def make_copy(status: :running, expires: 1.hour.ago, created: 25.hours.ago, source_id: source.id)
    copy = create(:database_service, server: server, status: status, creator: user,
                                     restore_copy_source_id: source_id,
                                     restore_copy_expires_at: expires)
    copy.update_columns(created_at: created, dsn: "postgres://r:p@copyhost:5432/#{copy.id[0, 8]}")
    AppDatabase.create!(app_record: app, database_service: copy, alias_name: "RESTORED")
    copy
  end

  def run = described_class.new.perform

  it "destroys an expired copy, unsets its env, and logs activity" do
    copy = make_copy
    app.env_vars.create!(key: "RESTORED_DATABASE_URL", value: copy.dsn)
    copy_id = copy.id

    run

    expect(DatabaseService.find_by(id: copy_id)).to be_nil
    expect(app.env_vars.find_by(key: "RESTORED_DATABASE_URL")).to be_nil
    expect(ops_log.map { |o| o[:kind] }).to eq([ "service.destroy" ])
    act = Activity.find_by(action: "database.restore_copy_expired")
    expect(act.metadata).to include("source_id" => source.id, "name" => copy.name)
  end

  it "leaves a RESTORED_DATABASE_URL holding a different value" do
    copy = make_copy
    app.env_vars.create!(key: "RESTORED_DATABASE_URL", value: "postgres://other:x@h:5432/d")
    run
    expect(app.env_vars.find_by(key: "RESTORED_DATABASE_URL").value).to eq("postgres://other:x@h:5432/d")
  end

  it "leaves a not-yet-expired copy alone" do
    copy = make_copy(expires: 1.hour.from_now, created: 1.hour.ago)
    run
    expect(DatabaseService.find_by(id: copy.id)).to be_present
    expect(ops_log).to be_empty
  end

  it "still destroys when the source row is already deleted" do
    copy = make_copy(source_id: SecureRandom.uuid)
    run
    expect(DatabaseService.find_by(id: copy.id)).to be_nil
  end

  it "destroys copies stuck in creating/error for over 6 hours, not fresh ones" do
    stuck = make_copy(status: :creating, expires: nil, created: 7.hours.ago)
    errored = make_copy(status: :error, expires: nil, created: 7.hours.ago)
    fresh = make_copy(status: :creating, expires: nil, created: 1.hour.ago)
    run
    expect(DatabaseService.where(id: [ stuck.id, errored.id ])).to be_empty
    expect(DatabaseService.find_by(id: fresh.id)).to be_present
  end

  it "reports one failing copy to Sentry and continues" do
    first = make_copy
    second = make_copy
    allow(DatabaseProvisioner).to receive(:destroy!).and_wrap_original do |m, **kw|
      raise "boom" if kw[:database_service].id == first.id
      m.call(**kw)
    end
    run
    expect(Sentry).to have_received(:capture_exception).with(instance_of(RuntimeError), extra: { database_service_id: first.id })
    expect(DatabaseService.find_by(id: second.id)).to be_nil
  end

  it "destroys a running copy with no expiry older than 6 hours, not a fresh one" do
    stuck = make_copy(status: :running, expires: nil, created: 7.hours.ago)
    fresh = make_copy(status: :running, expires: nil, created: 1.hour.ago)
    run
    expect(DatabaseService.find_by(id: stuck.id)).to be_nil
    expect(DatabaseService.find_by(id: fresh.id)).to be_present
  end

  it "passes keep_row_on_timeout: true to the provisioner" do
    copy = make_copy
    allow(DatabaseProvisioner).to receive(:destroy!)
    run
    expect(DatabaseProvisioner).to have_received(:destroy!).with(database_service: copy, keep_row_on_timeout: true)
  end

  it "keeps the row (status error) when the host destroy times out, so the next sweep retries" do
    copy = make_copy
    allow(Services::Ops).to receive(:issue_and_wait!).and_raise(Services::Ops::Timeout, "slow")
    run
    expect(copy.reload.status).to eq("error")
  end
end
