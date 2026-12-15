# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dashboard::ErrorIssues", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { users(:one) }
  let(:team) { user.teams.first }
  let(:app_record) { create(:app_record, team: team) }
  let(:base) { "/dashboard/apps/#{app_record.id}" }

  def release_with_deploy(version, **deploy_attrs)
    rel = create(:release, app_record: app_record, version: version)
    create(:deploy, :succeeded, app_record: app_record, release: rel, **deploy_attrs)
    rel.reload
  end

  def viewer
    User.create!(email: "errors-viewer@example.com", password: "password123456").tap do |v|
      TeamMembership.create!(user: v, team: team, role: :viewer)
    end
  end

  before { sign_in user }

  describe "index" do
    it "lists open issues for a team member, escaping titles" do
      create(:error_issue, app_record: app_record, title: "<script>alert(1)</script>")
      create(:error_issue, app_record: app_record, title: "Resolved one", status: "resolved")
      get "#{base}/issues"
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("&lt;script&gt;alert(1)&lt;/script&gt;")
      expect(response.body).not_to include("<script>alert(1)")
      expect(response.body).not_to include("Resolved one")
    end

    it "shows how many events went unrecorded over the monthly cap" do
      create(:error_issue, app_record: app_record)
      app_record.update_columns(errors_month: Time.now.utc.strftime("%Y-%m"), errors_monthly_count: 50_007)
      get "#{base}/issues"
      expect(response.body).to include("7 errors not recorded")
    end

    it "filters by status" do
      create(:error_issue, app_record: app_record, title: "Resolved one", status: "resolved")
      get "#{base}/issues", params: { status: "resolved" }
      expect(response.body).to include("Resolved one")
    end

    it "defaults to issues since the current release and can show all releases" do
      r1 = release_with_deploy(1)
      release_with_deploy(2)
      create(:error_issue, app_record: app_record, title: "Old problem", first_release: r1)
      get "#{base}/issues"
      expect(response.body).not_to include("Old problem")
      get "#{base}/issues", params: { since_release: "all" }
      expect(response.body).to include("Old problem")
    end

    it "still lists an issue with no first release in the default view" do
      release_with_deploy(1)
      create(:error_issue, app_record: app_record, title: "No release yet", first_release: nil)
      get "#{base}/issues"
      expect(response.body).to include("No release yet")
    end

    it "shows 24h and total counts" do
      issue = create(:error_issue, app_record: app_record, event_count: 321)
      create(:error_issue_day, error_issue: issue, day: Date.current, count: 7)
      get "#{base}/issues"
      expect(response.body).to include("321")
      expect(response.body).to include(">7<")
    end

    it "redirects another team's user" do
      sign_out user
      sign_in users(:two)
      get "#{base}/issues"
      expect(response).to redirect_to(root_path)
    end

    it "lets a viewer read" do
      create(:error_issue, app_record: app_record, title: "Visible")
      sign_out user
      sign_in viewer
      get "#{base}/issues"
      expect(response.body).to include("Visible")
    end

    it "shows the setup state with the DSN when the app has had no issues" do
      allow_any_instance_of(AppRecord).to receive(:errors_dsn).and_return("https://k@errors.example.com/1")
      get "#{base}/issues"
      expect(response.body).to include("https://k@errors.example.com/1")
      expect(response.body).to include("sentry-ruby", "@sentry/node", "@sentry/nextjs")
    end

    it "shows the over-cap banner" do
      app_record.update!(errors_month: Time.now.utc.strftime("%Y-%m"), errors_monthly_count: 50_000)
      get "#{base}/issues"
      expect(response.body).to include("50,000")
      expect(response.body).to include("limit")
    end

    it "shows the email toggle state and the Use Wokku errors button only with a custom SENTRY_DSN" do
      get "#{base}/issues"
      expect(response.body).not_to include("Use Wokku errors")
      app_record.env_vars.create!(key: "SENTRY_DSN", value: "https://x@o1.ingest.example.com/1")
      get "#{base}/issues"
      expect(response.body).to include("Use Wokku errors")
      expect(response.body).not_to include("o1.ingest.example.com")
    end
  end

  describe "show" do
    let(:issue) { create(:error_issue, app_record: app_record, title: "Boom") }

    def payload(extra = {})
      {
        "message" => "boom",
        "environment" => "production", "release" => "abc",
        "tags" => { "k" => "<i>v</i>" },
        "request" => { "method" => "GET", "url" => "https://example.com/x", "headers" => { "Cookie" => "[Filtered]" } },
        "exception" => { "values" => [ { "type" => "RuntimeError", "value" => "<b>bad</b>", "stacktrace" => { "frames" => [
          { "filename" => "lib/gem.rb", "lineno" => 3, "function" => "outer", "in_app" => false },
          { "filename" => "app/thing.rb", "lineno" => 9, "function" => "call", "in_app" => true,
            "context_line" => "raise '<img src=x>'", "pre_context" => [ "a" ], "post_context" => [ "b" ] }
        ] } } ] }
      }.merge(extra)
    end

    it "renders the escaped stack trace, request, tags and 14-day counts" do
      create(:error_event, error_issue: issue, payload: ErrorEvent.encode(payload))
      create(:error_issue_day, error_issue: issue, day: Date.current, count: 4)
      get "#{base}/issues/#{issue.id}"
      expect(response).to have_http_status(:ok)
      b = response.body
      expect(b).to include("app/thing.rb", "lib/gem.rb", "&lt;img src=x&gt;", "&lt;b&gt;bad&lt;/b&gt;", "&lt;i&gt;v&lt;/i&gt;", "https://example.com/x")
      expect(b).not_to include("<img src=x>")
      expect(b.index("app/thing.rb")).to be < b.index("lib/gem.rb")
    end

    it "links View logs at the sample time plus/minus two minutes" do
      at = Time.utc(2026, 12, 1, 10, 0, 0)
      create(:error_event, error_issue: issue, occurred_at: at)
      get "#{base}/issues/#{issue.id}"
      expect(CGI.unescapeHTML(response.body)).to include("since=2026-12-01T09%3A58%3A00Z", "until=2026-12-01T10%3A02%3A00Z")
    end

    it "gives a foreign user the same response for an existing and a random issue id" do
      sign_out user
      sign_in users(:two)
      get "#{base}/issues/#{issue.id}"
      first = [ response.status, response.location ]
      get "#{base}/issues/#{SecureRandom.uuid}"
      expect([ response.status, response.location ]).to eq(first)
      expect(first.first).to eq(302)
    end

    it "does not show another app's issue under this app" do
      other = create(:error_issue)
      get "#{base}/issues/#{other.id}"
      expect(response).to have_http_status(:not_found)
    end

    context "rollback button" do
      before { allow(RollbackArtifactResolver).to receive(:recorded?).and_return(true) }

      it "shows for a v2 issue with a v1 candidate on a v2 app" do
        r1 = release_with_deploy(1, image_ref: "127.0.0.1:5000/x:1")
        r2 = release_with_deploy(2)
        issue.update!(first_release: r2)
        get "#{base}/issues/#{issue.id}"
        expect(response.body).to include("#{base}/releases/#{r1.id}/rollback")
      end

      it "never targets the release already running after a rollback" do
        release_with_deploy(1)
        release_with_deploy(2)
        release_with_deploy(3)
        r4 = create(:release, app_record: app_record, version: 4)
        create(:deploy, app_record: app_record, release: r4, status: :failed)
        issue.update!(first_release: r4)
        get "#{base}/issues/#{issue.id}"
        expect(response.body).not_to include("/releases/#{app_record.releases.find_by(version: 3).id}/rollback")
      end

      it "is hidden when the issue started in v1 and the app_record is on v4" do
        r1 = release_with_deploy(1)
        release_with_deploy(2)
        release_with_deploy(3)
        release_with_deploy(4)
        issue.update!(first_release: r1)
        get "#{base}/issues/#{issue.id}"
        expect(response.body).not_to include("/rollback")
      end

      it "is hidden when no earlier release is rollback-able" do
        release_with_deploy(1)
        r2 = release_with_deploy(2)
        issue.update!(first_release: r2)
        allow(RollbackArtifactResolver).to receive(:recorded?).and_return(false)
        get "#{base}/issues/#{issue.id}"
        expect(response.body).not_to include("/rollback")
      end
    end
  end

  describe "update" do
    let(:issue) { create(:error_issue, app_record: app_record) }

    it "resolves and ignores" do
      patch "#{base}/issues/#{issue.id}", params: { status: "resolved" }
      expect(issue.reload).to be_resolved
      patch "#{base}/issues/#{issue.id}", params: { status: "ignored" }
      expect(issue.reload).to be_ignored
    end

    it "sets resolved_at so a later event regresses the issue" do
      patch "#{base}/issues/#{issue.id}", params: { status: "resolved" }
      expect(issue.reload.resolved_at).to be_present
      later = { "event_id" => "f" * 32, "level" => "error", "message" => "again" }
      allow(Errors::Fingerprint).to receive(:for).and_return(issue.fingerprint)
      line = { "app_id" => app_record.id, "received_at" => 1.minute.from_now.iso8601(6), "event" => later }
      expect { Errors::Ingest.call(server: app_record.server, lines: [ line ]) }
        .to have_enqueued_job(Errors::NotifyJob).with([ issue.id ], "regressed")
      expect(issue.reload).to be_open
      expect(issue.regressed_at).to be_present
    end

    it "rejects unknown statuses" do
      patch "#{base}/issues/#{issue.id}", params: { status: "bogus" }
      expect(issue.reload).to be_open
    end

    it "blocks a viewer" do
      sign_out user
      sign_in viewer
      patch "#{base}/issues/#{issue.id}", params: { status: "resolved" }
      expect(issue.reload).to be_open
    end
  end

  describe "settings" do
    it "toggles email" do
      patch "#{base}/error_settings", params: { errors_email_enabled: "0" }
      expect(app_record.reload.errors_email_enabled).to be(false)
      patch "#{base}/error_settings", params: { errors_email_enabled: "1" }
      expect(app_record.reload.errors_email_enabled).to be(true)
    end

    it "rotates the key" do
      old = app_record.errors_public_key
      post "#{base}/error_settings/rotate_key"
      expect(app_record.reload.errors_public_key).not_to eq(old)
    end

    it "removes a custom SENTRY_DSN" do
      app_record.env_vars.create!(key: "SENTRY_DSN", value: "https://x@o1.ingest.example.com/1")
      expect { delete "#{base}/error_settings/custom_dsn" }.to change { app_record.env_vars.where(key: "SENTRY_DSN").count }.by(-1)
    end

    it "blocks a viewer from every setting" do
      sign_out user
      sign_in viewer
      old = app_record.errors_public_key
      patch "#{base}/error_settings", params: { errors_email_enabled: "0" }
      post "#{base}/error_settings/rotate_key"
      expect(app_record.reload.errors_email_enabled).to be(true)
      expect(app_record.errors_public_key).to eq(old)
    end
  end

  describe "overview badge" do
    it "counts new issues since the current release and hides at zero" do
      get "/dashboard/apps/#{app_record.id}"
      expect(response.body).not_to include("new issues since release")
      r1 = release_with_deploy(1)
      create_list(:error_issue, 2, app_record: app_record, first_release: r1)
      get "/dashboard/apps/#{app_record.id}"
      expect(response.body).to include("2 new issues since release v1")
    end
  end
end
