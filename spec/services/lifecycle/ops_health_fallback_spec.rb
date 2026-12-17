require "rails_helper"

RSpec.describe Lifecycle::Ops, "health check fallback" do
  include ActiveJob::TestHelper

  let(:server) { create(:server, auto_healthchecks_enabled: true) }
  let(:app) { create(:app_record, server: server, container_port: 3000) }
  let(:error) { "wokku-#{app.name}-web: the new version can't take the automatic health check — reason: no answer on port 3000 (connection refused)" }
  let(:issued) { [] }

  before do
    create(:team_membership, team: app.team, role: :admin)
    create(:dyno_allocation, app_record: app, dyno_tier: create(:dyno_tier), process_type: "web")
    allow(described_class).to receive(:live_web_spec).and_return([ nil, nil ])
    create(:deploy, :succeeded, :wokkud, app_record: app, formation_json: { "web" => "puma" })
    # First converge fails unsuitable; every later one succeeds.
    allow(described_class).to receive(:issue!).and_wrap_original do |m, *a, **kw|
      op = m.call(*a, **kw.merge(wait: false))
      issued << op
      if issued.size == 1
        op.update!(status: :failed, error: error, error_code: "health_check_unsuitable")
        raise described_class::Failed, op
      end
      op.tap { op.update!(status: :succeeded) }
    end
  end

  it "turns the check off, mails the admins, and converges again without a health block" do
    expect { described_class.converge!(app) }.to have_enqueued_mail(HealthCheckMailer, :fallback).exactly(:once)
    app.reload
    expect(app.health_check_mode).to eq("off")
    expect(app.health_check_fallback_reason).to eq("no answer on port 3000 (connection refused)")
    expect(app.health_check_fallback_at).to be_present
    expect(issued.size).to eq(2)
    expect(issued.first.params["services"]["web"]).to have_key("health")
    expect(issued.last.params["services"]["web"]).not_to have_key("health")
    expect(Activity.where(action: "app.health_check_fallback", target_id: app.id)).to exist
  end

  it "re-raises when the app has passed a check before" do
    app.update!(health_check_passed_at: 1.day.ago)
    expect { described_class.converge!(app) }.to raise_error(described_class::Failed)
    expect(enqueued_jobs.map { _1["job_class"] }).not_to include("ActionMailer::MailDeliveryJob")
    expect(app.reload.health_check_mode).to eq("auto")
    expect(issued.size).to eq(1)
  end

  it "re-raises when the owner chose a path" do
    app.update!(health_check_mode: "path", health_check_path: "/up")
    expect { described_class.converge!(app) }.to raise_error(described_class::Failed)
    expect(app.reload.health_check_fallback_at).to be_nil
    expect(issued.size).to eq(1)
  end

  it "re-raises when the app already fell back once" do
    app.update!(health_check_fallback_at: 1.day.ago)
    expect { described_class.converge!(app) }.to raise_error(described_class::Failed)
    expect(issued.size).to eq(1)
  end

  it "still falls back and retries when the app has an unrelated invalid attribute" do
    app.update_columns(name: "Not Valid!", swarm_port: 20_500) # port preset: converge itself saves it with update!
    described_class.converge!(app)
    expect(app.reload.health_check_mode).to eq("off")
    expect(issued.size).to eq(2)
  end

  it "still retries when the email can't be sent" do
    allow(HealthCheckMailer).to receive(:fallback).and_raise("smtp down")
    described_class.converge!(app)
    expect(app.reload.health_check_mode).to eq("off")
    expect(issued.size).to eq(2)
  end

  it "raises the retry's own failure" do
    allow(described_class).to receive(:issue!).and_wrap_original do |m, *a, **kw|
      op = m.call(*a, **kw.merge(wait: false))
      issued << op
      op.update!(status: :failed, error: error, error_code: issued.size == 1 ? "health_check_unsuitable" : "rollout_failed")
      raise described_class::Failed, op
    end
    expect { described_class.converge!(app) }.to raise_error(described_class::Failed, /rollout_failed/)
    expect(issued.size).to eq(2)
  end
end
