# frozen_string_literal: true

require "rails_helper"
require File.expand_path("../../../db/migrate/20261217000003_add_traffic_events_to_push_notifications", __dir__)

RSpec.describe Traffic::Notifier do
  let(:team) { create(:team) }
  let(:admin) { create(:user) }
  let(:server) { create(:server, team: team, traffic_alerts_enabled: true) }
  let(:app) { create(:app_record, team: team, server: server, name: "shop") }
  let(:trigger) { { "buckets" => [ { "error_5xx" => 30, "total" => 500, "rate" => 0.06 }, { "error_5xx" => 30, "total" => 500, "rate" => 0.06 } ] } }
  let(:alert) { create(:app_traffic_alert, app_record: app, kind: "errors_high", opened_at: Time.current, trigger: trigger) }

  before do
    create(:team_membership, team: team, user: admin, role: :admin)
    allow(Rails.logger).to receive(:info)
  end

  def fired = [].tap { |a| allow_any_instance_of(described_class).to receive(:fire_team_event) { |_, _t, e, c| a << [ e, c ] } }

  it "emails admins and fires the channel event" do
    events = fired
    expect { described_class.call(alert, :opened) }.to have_enqueued_mail(TrafficMailer, :alert)
    name, ctx = events.first
    expect(name).to eq("app_errors_high")
    expect(Traffic::Message.body(name, ctx)).to start_with("6.0% of requests to shop failed (5xx) in the last 10 minutes, 60 errors.")
    expect(alert.reload.notified_at).to be_present
  end

  it "only logs a dry run when the server gate is off" do
    server.update!(traffic_alerts_enabled: false)
    expect { described_class.call(alert, :opened) }.not_to have_enqueued_mail
    expect(Rails.logger).to have_received(:info).with("traffic-alert dry-run: errors_high open shop")
    expect(alert.reload.notified_at).to be_nil
  end

  it "sends nothing when the app gate is off" do
    app.update!(traffic_alerts_enabled: false)
    expect { described_class.call(alert, :opened) }.not_to have_enqueued_mail
    expect(AppTrafficAlert.count).to eq(1)
  end

  it "rate limits a second opening within 6 hours" do
    create(:app_traffic_alert, app_record: app, kind: "errors_high", opened_at: 2.hours.ago, closed_at: 1.hour.ago, notified_at: 2.hours.ago)
    expect { described_class.call(alert, :opened) }.not_to have_enqueued_mail
    expect(alert.reload.notified_at).to be_nil
  end

  it "does not send a recovery for an alert that never notified" do
    expect { described_class.call(alert, :closed) }.not_to have_enqueued_mail
  end

  it "sends a recovery with numbers from the latest closed buckets" do
    alert.update!(notified_at: 1.hour.ago, closed_at: Time.current)
    2.times do |i|
      create(:request_aggregate, app_record: app, bucket_start: RequestAggregate.bucket_for(Time.current - (i + 2) * 5.minutes),
             count_2xx: 95, error_5xx: 5, duration_buckets: [ 0, 0, 0, 0, 100 ] + [ 0 ] * 7)
    end
    events = fired
    expect { described_class.call(alert, :closed) }.to have_enqueued_mail(TrafficMailer, :alert)
    name, ctx = events.first
    expect(name).to eq("app_traffic_recovered")
    expect(Traffic::Message.body(name, ctx)).to start_with("Errors on shop are back down: 5xx 5.0% of requests. Monitor: ")
  end

  it "says which alert recovered, and names one that is still open instead of calling it normal" do
    slow = create(:app_traffic_alert, app_record: app, kind: "slow", opened_at: 1.hour.ago, closed_at: Time.current)
    ctx = described_class.context(slow, :closed)
    expect(Traffic::Message.body("app_traffic_recovered", ctx)).to start_with("shop is fast again.")
    expect(ctx).not_to have_key("still_open")

    ctx = described_class.context(alert, :closed) # errors_high closes while slow...
    expect(ctx).not_to have_key("still_open")
    slow.update!(closed_at: nil)
    ctx = described_class.context(alert, :closed) # ...is still open
    body = Traffic::Message.body("app_traffic_recovered", ctx)
    expect(body).to start_with("Errors on shop are back down. Still open: slow responses.")
    expect(body).not_to include("normal")
  end

  it "uses a per-kind recovery subject" do
    alert.update!(notified_at: 1.hour.ago, closed_at: Time.current)
    mail = TrafficMailer.alert(alert, "app_traffic_recovered", [ "a@example.com" ])
    expect(mail.subject).to eq("[Wokku] Errors on shop are back down")
  end

  it "formats slow alerts with and without a baseline, and the +Inf sentinel" do
    s = create(:app_traffic_alert, app_record: app, kind: "slow", trigger: { "p95_ms" => [ 3600, 3800 ], "baseline_ms" => 850 })
    expect(Traffic::Message.body("app_slow", described_class.context(s, :opened))).to start_with("shop got slower: p95 3.8 s, usually 850 ms.")
    s.update!(trigger: { "p95_ms" => [ 10_000, 10_000 ], "baseline_ms" => nil })
    expect(Traffic::Message.body("app_slow", described_class.context(s, :opened))).to start_with("shop got slower: p95 > 10 s.")
  end

  it "names a deploy that finished within 30 minutes before opening, not 40" do
    release = create(:release, app_record: app, version: 7)
    deploy = create(:deploy, :succeeded, app_record: app, release: release, finished_at: alert.opened_at - 20.minutes)
    release.update!(deploy: deploy)
    expect(described_class.context(alert, :opened)["deploy_version"]).to eq(7)
    deploy.update!(finished_at: alert.opened_at - 40.minutes)
    expect(described_class.context(alert, :opened)).not_to have_key("deploy_version")
  end

  it "lists recent error issue titles" do
    create(:error_issue, app_record: app, title: "Boom A", last_seen_at: 1.minute.ago)
    create(:error_issue, app_record: app, title: "Boom B", last_seen_at: 2.minutes.ago)
    create(:error_issue, app_record: app, title: "Old", last_seen_at: 2.hours.ago)
    body = Traffic::Message.body("app_errors_high", described_class.context(alert, :opened))
    expect(body).to include("Boom A").and include("Boom B")
    expect(body).not_to include("Old")
  end

  it "NotifyJob builds the copy for the three events" do
    ctx = { "app_name" => "shop", "errors_pct" => "6.0%", "errors_count" => 60, "p95" => "850 ms", "baseline" => "200 ms" }
    job = NotifyJob.new
    expect(job.send(:build_message, nil, "app_slow", ctx)).to eq("shop got slower: p95 850 ms, usually 200 ms.")
    expect(job.send(:build_message, nil, "app_traffic_recovered", ctx.merge("kind" => "slow"))).to eq("shop is fast again: p95 850 ms.")
    expect(job.send(:build_message, nil, "app_errors_high", ctx)).to include("6.0% of requests to shop failed")
  end

  it "migration appends events to push rows once" do
    n = Notification.create!(team: team, channel: :push, events: %w[app_down])
    2.times { AddTrafficEventsToPushNotifications.new.up }
    expect(n.reload.events).to eq(%w[app_down app_errors_high app_slow app_traffic_recovered])
  end

  describe "channels" do
    let(:evil) { '<b>x</b><a href="http://evil"> <!channel> &' }
    let(:ctx) { { "app_name" => "shop", "p95" => "3.8 s", "issues" => [ { "title" => evil } ] } }

    def post_payload(channel, config)
      n = Notification.create!(team: team, channel: channel, config: config, events: %w[app_slow])
      posted = nil
      allow_any_instance_of(NotifyJob).to receive(:post_json) { |_, _url, payload| posted = payload }
      NotifyJob.perform_now(n.id, "app_slow", 0, ctx)
      posted
    end

    it "escapes markup in Telegram text" do
      text = post_payload(:telegram, { "bot_token" => "T", "chat_id" => "C" })[:text]
      expect(text).to include("&lt;b&gt;x&lt;/b&gt;").and include("&lt;!channel&gt;")
      expect(text).not_to include("<b>")
    end

    it "escapes control characters in Slack text" do
      title = post_payload(:slack, { "url" => "https://hooks.slack.com/services/T/B/X" })[:attachments].first[:title]
      expect(title).to include("&lt;!channel&gt;").and include("&amp;")
      expect(title).not_to include("<!channel>")
    end

    it "delivers app_slow to a subscribed Slack/webhook row via fire_team_event" do
      n = Notification.create!(team: team, channel: :webhook, config: { "url" => "https://example.com/h" }, events: %w[app_slow])
      s = create(:app_traffic_alert, app_record: app, kind: "slow", trigger: { "p95_ms" => [ 3600, 3800 ] })
      expect { described_class.call(s, :opened) }.to have_enqueued_job(NotifyJob).with(n.id, "app_slow", 0, hash_including("app_name" => "shop"))
    end

    it "appends the deploy link" do
      body = Traffic::Message.body("app_slow", ctx.merge("deploy_version" => 7, "deploy_url" => "https://x/releases"))
      expect(body).to include("Since deploy v7.").and include("Deploy: https://x/releases")
    end
  end
end
