# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppOwnershipTransfer do
  include ActiveJob::TestHelper

  let(:app) { app_records(:one) }

  it "errors when the target user has no team yet" do
    target = create(:user) # team-less by default
    result = described_class.call(app: app, target_user: target)
    expect(result.ok?).to be(false)
    expect(result.error).to match(/no team/i)
  end

  it "errors when the target already owns the app" do
    target = create(:user, :with_personal_team)
    app.update!(created_by_id: target.id)
    result = described_class.call(app: app, target_user: target)
    expect(result.ok?).to be(false)
    expect(result.error).to match(/already owned/i)
  end

  it "moves the app to the target's team and reassigns the creator" do
    target = create(:user, :with_personal_team)
    result = described_class.call(app: app, target_user: target)
    expect(result.ok?).to be(true)
    expect(result.error).to be_nil
    expect(app.reload.team).to eq(target.teams.first)
    expect(app.created_by_id).to eq(target.id)
  end

  it "transfer enqueues a re-converge and a datastore reconcile" do
    target = create(:user, :with_personal_team)
    parent = create(:database_service, name: "dokku-shared-postgres", tier_name: "shared_host")
    tenant = create(:database_service, tier_name: "shared_free", shared: true, parent_service: parent)
    ded = create(:database_service)
    [ tenant, ded ].each { |d| AppDatabase.create!(app_record: app, database_service: d, alias_name: "A#{d.id[0, 4]}") }
    clear_enqueued_jobs
    described_class.call(app: app, target_user: target)
    expect(ApplyResourcesJob).to have_been_enqueued.with(app.id)
    [ tenant, parent, ded ].each { |d| expect(DatastoreReconcileJob).to have_been_enqueued.with(d.id) }
  end

  it "enqueues nothing when the transfer fails" do
    target = create(:user) # team-less
    described_class.call(app: app, target_user: target)
    expect(ApplyResourcesJob).not_to have_been_enqueued
  end

  it "surfaces validation failures as an error result" do
    target = create(:user, :with_personal_team)
    allow(app).to receive(:update!).and_raise(ActiveRecord::RecordInvalid.new(app))
    result = described_class.call(app: app, target_user: target)
    expect(result.ok?).to be(false)
    expect(result.error).to be_present
  end
end
