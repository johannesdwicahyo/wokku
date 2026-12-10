require "rails_helper"

RSpec.describe AppDatabase do
  it "app_record and database_service combination is unique" do
    existing = app_databases(:one)
    duplicate = AppDatabase.new(
      app_record: existing.app_record,
      database_service: existing.database_service,
      alias_name: "OTHER"
    )
    expect(duplicate).not_to be_valid
    expect(duplicate.errors[:app_record_id]).to include("has already been taken")
  end

  describe "reconcile on link" do
    include ActiveJob::TestHelper

    it "enqueues a reconcile for the linked service" do
      db = create(:database_service)
      expect {
        AppDatabase.create!(app_record: app_records(:one), database_service: db, alias_name: "X")
      }.to have_enqueued_job(DatastoreReconcileJob).with(db.id)
    end

    it "also enqueues one for the shared parent of a tenant" do
      parent = create(:database_service, name: "dokku-shared-postgres", tier_name: "shared_host")
      tenant = create(:database_service, tier_name: "shared_free", shared: true, parent_service: parent)
      expect {
        AppDatabase.create!(app_record: app_records(:one), database_service: tenant, alias_name: "X")
      }.to have_enqueued_job(DatastoreReconcileJob).with(tenant.id)
        .and have_enqueued_job(DatastoreReconcileJob).with(parent.id)
    end
  end

  it "alias_name is required" do
    ad = AppDatabase.new(app_record: app_records(:one), database_service: database_services(:two))
    expect(ad).not_to be_valid
    expect(ad.errors[:alias_name]).to include("can't be blank")
  end
end
