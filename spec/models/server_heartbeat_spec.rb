# spec/models/server_heartbeat_spec.rb
require "rails_helper"

RSpec.describe Server, "#record_heartbeat!" do
  let(:server) { create(:server) }

  it "stores vitals, timestamps the beat, and marks the host ok" do
    server.record_heartbeat!(vitals: { "docker" => "ok", "disk_used_pct" => 42.0 }, agent_version: "0.1.0")
    expect(server.reload).to have_attributes(
      heartbeat_status: "ok", agent_version: "0.1.0",
      vitals: hash_including("disk_used_pct" => 42.0)
    )
    expect(server.heartbeat_at).to be_within(2.seconds).of(Time.current)
  end

  it "keeps host_traffic out of stored vitals but still writes traffic rows" do
    app = create(:app_record, server: server)
    create(:domain, app_record: app, hostname: "shop.wokku.app")
    bounds = [ 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 ]
    beat = ->(n) {
      { "docker" => "ok", "traffic_bounds" => bounds,
        "host_traffic" => { "shop.wokku.app" => { "classes" => { "2xx" => n }, "buckets" => Array.new(12, n), "sum" => 0.1, "count" => n } } }
    }
    server.record_heartbeat!(vitals: beat.(1))
    server.record_heartbeat!(vitals: beat.(5))
    expect(server.reload.vitals.keys).not_to include("host_traffic", "traffic_bounds")
    expect(RequestAggregate.find_by(app_record_id: app.id).count_2xx).to eq(4)
  end

  it "marks the host degraded when docker is down" do
    server.record_heartbeat!(vitals: { "docker" => "down", "disk_used_pct" => 10.0 }, agent_version: "0.1.0")
    expect(server.reload.heartbeat_status).to eq("degraded")
  end

  it "marks the host degraded when disk crosses the threshold" do
    server.record_heartbeat!(vitals: { "docker" => "ok", "disk_used_pct" => 91.5 }, agent_version: "0.1.0")
    expect(server.reload.heartbeat_status).to eq("degraded")
  end

  it "emails the founder when a down host starts beating again" do
    server.update_columns(heartbeat_status: "down", agent_version: "0.1.0")
    expect {
      server.record_heartbeat!(vitals: { "docker" => "ok" }, agent_version: "0.1.0")
    }.to have_enqueued_mail(OpsMailer, :host_recovered)
  end

  it "sends a degraded-flavored recovery when a down host resumes degraded" do
    server.update_columns(heartbeat_status: "down", agent_version: "0.1.0")
    expect {
      server.record_heartbeat!(vitals: { "docker" => "ok", "disk_used_pct" => 95.0 }, agent_version: "0.1.0")
    }.to have_enqueued_mail(OpsMailer, :host_recovered)
    expect(server.reload.heartbeat_status).to eq("degraded")
  end

  describe "#heartbeat_stale?" do
    it "is stale with no beat ever" do
      expect(server.heartbeat_stale?).to be(true)
    end

    it "is stale past HEARTBEAT_DOWN_AFTER" do
      server.update_columns(heartbeat_at: 61.seconds.ago)
      expect(server.heartbeat_stale?).to be(true)
    end

    it "is fresh inside the window" do
      server.update_columns(heartbeat_at: 10.seconds.ago)
      expect(server.heartbeat_stale?).to be(false)
    end
  end

  describe "#pending_build_deploys" do
    it "returns only this server's unclaimed wokkud builds still in building" do
      server = create(:server)
      app = create(:app_record, server: server)
      pending = create(:deploy, app_record: app, status: :building, builder: "wokkud")
      create(:deploy, app_record: app, status: :building, builder: "wokkud", build_picked_up_at: Time.current) # claimed
      create(:deploy, app_record: app, status: :building) # dokku build
      create(:deploy, app_record: app, status: :succeeded, builder: "wokkud") # terminal
      other_app = create(:app_record) # different server
      create(:deploy, app_record: other_app, status: :building, builder: "wokkud")

      expect(server.pending_build_deploys).to contain_exactly(pending)
    end
  end

  it "closes the open host incident on the recovery beat" do
    server = create(:server)
    server.update_columns(agent_version: "0.2.0", heartbeat_status: "down")
    incident = Incident.open!(subject: server, reason: "host_down")

    server.record_heartbeat!(vitals: { "docker" => "ok", "disk_used_pct" => 10.0 })

    expect(incident.reload.resolved_at).to be_present
  end

  it "still sends the recovery mail when resolving the incident raises" do
    server = create(:server)
    server.update_columns(agent_version: "0.2.0", heartbeat_status: "down")
    incident = Incident.open!(subject: server, reason: "host_down")
    allow(Incident).to receive(:open_for).and_raise(ActiveRecord::StaleObjectError)

    expect {
      server.record_heartbeat!(vitals: { "docker" => "ok", "disk_used_pct" => 10.0 })
    }.to have_enqueued_mail(OpsMailer, :host_recovered)
    expect(incident.reload.resolved_at).to be_nil
  end

  describe "managed-service stats ingestion (Task 12)" do
    it "ingests per-service stats from vitals" do
      db = create(:database_service, server: server, wokkud_managed: true)
      server.record_heartbeat!(vitals: {
        "docker" => "ok",
        "services" => [ { "name" => db.name, "db_bytes" => 123, "mem_used_mb" => 45 } ]
      })
      expect(db.reload.live_db_bytes).to eq(123)
      expect(db.live_mem_used_mb).to eq(45)
      expect(db.live_metrics_at).to be_present
    end

    it "ignores services that are not wokkud_managed on this server" do
      db = create(:database_service, server: server, wokkud_managed: false)
      server.record_heartbeat!(vitals: {
        "docker" => "ok",
        "services" => [ { "name" => db.name, "db_bytes" => 123, "mem_used_mb" => 45 } ]
      })
      expect(db.reload.live_db_bytes).to be_nil
    end

    it "does not fail the heartbeat when service stats blow up" do
      create(:database_service, server: server, wokkud_managed: true)
      allow_any_instance_of(ActiveRecord::Relation).to receive(:update_all).and_raise(StandardError, "boom")

      expect {
        server.record_heartbeat!(vitals: { "docker" => "ok", "services" => [ { "name" => "whatever" } ] })
      }.not_to raise_error
      expect(server.reload.heartbeat_status).to eq("ok")
    end

    it "completes core heartbeat even when service stats loop raises — rescue scope is narrowed" do
      # Verify that when stats loop raises, the core write (update_columns) has
      # already persisted heartbeat_at/heartbeat_status/vitals, and the method
      # returns normally. The rescue only wraps the stats loop, not the core.
      create(:database_service, server: server, wokkud_managed: true)
      allow_any_instance_of(ActiveRecord::Relation).to receive(:update_all).and_raise(StandardError, "stats boom")

      old_heartbeat_at = server.heartbeat_at
      server.record_heartbeat!(vitals: { "docker" => "ok", "disk_used_pct" => 42.0, "services" => [ { "name" => "whatever" } ] })

      server.reload
      expect(server.heartbeat_status).to eq("ok")
      expect(server.heartbeat_at).to be_after(old_heartbeat_at || 1.minute.ago)
      expect(server.vitals).to include("disk_used_pct" => 42.0)
    end

    it "propagates core-write failures — they are not swallowed by stats rescue" do
      # Verify that if the core update_columns fails, the exception propagates
      # and is not caught by the narrow rescue around the stats loop.
      create(:database_service, server: server, wokkud_managed: true)
      allow(server).to receive(:update_columns).and_raise(ActiveRecord::ReadOnlyRecord, "read-only")

      expect {
        server.record_heartbeat!(vitals: { "docker" => "ok", "services" => [] })
      }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
  end

  # Self-host has no SSH metrics path, so app memory/CPU read 0 forever
  # (2026-11-16 visual audit). wokkud now ships per-service docker stats.
  describe "app stats" do
    let!(:foo)    { create(:app_record, server: server, name: "foo") }
    let!(:foobar) { create(:app_record, server: server, name: "foo-bar") }

    it "stores live CPU/memory per app, summing its processes, longest name wins" do
      server.record_heartbeat!(vitals: { "docker" => "ok", "app_stats" => {
        "wokku-foo-web"        => { "cpu_pct" => 1.5, "mem_mb" => 40, "mem_limit_mb" => 256 },
        "wokku-foo-worker"     => { "cpu_pct" => 0.5, "mem_mb" => 10, "mem_limit_mb" => 128 },
        "wokku-foo-bar-web"    => { "cpu_pct" => 9.0, "mem_mb" => 300, "mem_limit_mb" => 512 },
        "wokku-unknown-web"    => { "cpu_pct" => 99, "mem_mb" => 999, "mem_limit_mb" => 999 }
      } })
      expect(foo.reload).to have_attributes(live_cpu_pct: 2.0, live_mem_used_mb: 50, live_mem_limit_mb: 384)
      expect(foo.live_metrics_at).to be_within(2.seconds).of(Time.current)
      expect(foobar.reload).to have_attributes(live_mem_used_mb: 300, live_mem_limit_mb: 512)
    end

    it "never breaks the beat on malformed stats" do
      expect { server.record_heartbeat!(vitals: { "docker" => "ok", "app_stats" => "nope" }) }.not_to raise_error
      expect(server.reload.heartbeat_status).to eq("ok")
    end
  end
end
