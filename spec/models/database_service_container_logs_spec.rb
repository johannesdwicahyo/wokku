require "rails_helper"

# A dedicated database's container logs are stored unattributed under
# "dokku.<type>.<name>"; they leave with the database instead of sitting out
# the 30-day orphan window.
RSpec.describe DatabaseService, "container logs on destroy" do
  let(:server) { create(:server) }

  def log(container, on: server) = Log.create!(server: on, container: container, ts: Time.current, line: "x")

  it "deletes the dedicated database's container logs" do
    db = create(:database_service, server: server, service_type: "postgres", name: "gone-db", tier_name: "basic")
    mine = log("dokku.postgres.gone-db")
    other = log("dokku.postgres.other-db")
    elsewhere = log("dokku.postgres.gone-db", on: create(:server))
    db.destroy
    expect(Log.exists?(mine.id)).to be(false)
    expect(Log.exists?(other.id)).to be(true)
    expect(Log.exists?(elsewhere.id)).to be(true)
  end

  it "leaves the shared parent's logs when a shared tenant goes" do
    parent = create(:database_service, server: server, service_type: "postgres", name: "dokku-shared-postgres",
                                       tier_name: "shared_host", shared: false)
    tenant = create(:database_service, server: server, service_type: "postgres", name: "tenant-db",
                                       tier_name: "shared_free", shared: true, parent_service: parent)
    kept = log("dokku-shared-postgres")
    tenant.destroy
    expect(Log.exists?(kept.id)).to be(true)
  end
end
