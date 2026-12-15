require "rails_helper"

RSpec.describe "API v1 error issues", type: :request do
  let(:user) { users(:one) }
  let(:app_record) { app_records(:one) }
  let(:headers) { { "Authorization" => "Bearer #{api_v1_token_for(user)}" } }
  let(:base) { "/api/v1/apps/#{app_record.id}/issues" }

  def viewer_headers
    v = User.create!(email: "api-viewer@example.com", password: "password123456")
    TeamMembership.create!(user: v, team: app_record.team, role: :viewer)
    { "Authorization" => "Bearer #{api_v1_token_for(v)}" }
  end

  describe "GET /apps/:app_id/issues" do
    it "lists issues with the documented fields and never a payload" do
      issue = create(:error_issue, app_record: app_record, title: "Boom")
      create(:error_issue_day, error_issue: issue, day: Date.current, count: 3)
      create(:error_issue_day, error_issue: issue, day: 5.days.ago.to_date, count: 9)
      create(:error_event, error_issue: issue)

      get base, headers: headers

      expect(response).to have_http_status(:ok)
      row = JSON.parse(response.body).first
      expect(row.keys).to match_array(%w[id title culprit level status event_count count_24h first_release first_seen_at last_seen_at])
      expect(row).to include("id" => issue.id, "title" => "Boom", "status" => "open", "count_24h" => 3)
      expect(response.body).not_to include("latest_event")
    end

    it "filters by status" do
      create(:error_issue, app_record: app_record, title: "Open one")
      create(:error_issue, app_record: app_record, title: "Done one", status: "resolved")
      get base, params: { status: "resolved" }, headers: headers
      expect(JSON.parse(response.body).map { _1["title"] }).to eq([ "Done one" ])
    end

    it "filters by since_release (version), keeping issues with no release" do
      r1 = create(:release, app_record: app_record, version: 101)
      r2 = create(:release, app_record: app_record, version: 102)
      create(:error_issue, app_record: app_record, title: "Old", first_release: r1)
      create(:error_issue, app_record: app_record, title: "New", first_release: r2)
      create(:error_issue, app_record: app_record, title: "Unknown")
      get base, params: { since_release: 102 }, headers: headers
      expect(JSON.parse(response.body).map { _1["title"] }).to contain_exactly("New", "Unknown")
    end

    it "lets a viewer read" do
      create(:error_issue, app_record: app_record)
      get base, headers: viewer_headers
      expect(response).to have_http_status(:ok)
    end

    it "404s for another team's app" do
      get "/api/v1/apps/#{app_records(:two).id}/issues", headers: headers
      expect(response).to have_http_status(:not_found)
    end

    it "401s without a token" do
      get base
      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "GET /issues/:id" do
    it "adds latest_event, the newest payload that was not pruned" do
      issue = create(:error_issue, app_record: app_record)
      create(:error_event, error_issue: issue, occurred_at: 2.hours.ago, payload: ErrorEvent.encode({ "message" => "older" }))
      create(:error_event, error_issue: issue, occurred_at: 1.hour.ago, payload: ErrorEvent.encode({ "message" => "newer" }))
      create(:error_event, error_issue: issue, occurred_at: 1.minute.ago, payload: nil)

      get "/api/v1/issues/#{issue.id}", headers: headers

      body = JSON.parse(response.body)
      expect(body["latest_event"]).to eq("message" => "newer")
      expect(body["id"]).to eq(issue.id)
    end

    it "returns null latest_event when every payload was pruned" do
      issue = create(:error_issue, app_record: app_record)
      create(:error_event, error_issue: issue, payload: nil)
      get "/api/v1/issues/#{issue.id}", headers: headers
      expect(JSON.parse(response.body)["latest_event"]).to be_nil
    end

    it "404s for another team's issue" do
      other = create(:error_issue, app_record: app_records(:two))
      get "/api/v1/issues/#{other.id}", headers: headers
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "PATCH /issues/:id" do
    let(:issue) { create(:error_issue, app_record: app_record) }

    it "resolves, setting resolved_at, and reopens, clearing it" do
      patch "/api/v1/issues/#{issue.id}", params: { status: "resolved" }, headers: headers
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["status"]).to eq("resolved")
      expect(issue.reload.resolved_at).to be_present

      patch "/api/v1/issues/#{issue.id}", params: { status: "open" }, headers: headers
      expect(issue.reload).to be_open
      expect(issue.resolved_at).to be_nil
    end

    it "keeps the first resolved_at when resolved twice" do
      patch "/api/v1/issues/#{issue.id}", params: { status: "resolved" }, headers: headers
      first = issue.reload.resolved_at
      travel 1.hour do
        patch "/api/v1/issues/#{issue.id}", params: { status: "resolved" }, headers: headers
      end
      expect(issue.reload.resolved_at).to eq(first)
    end

    it "ignores" do
      patch "/api/v1/issues/#{issue.id}", params: { status: "ignored" }, headers: headers
      expect(issue.reload).to be_ignored
    end

    it "422s on an unknown status in the API error shape" do
      patch "/api/v1/issues/#{issue.id}", params: { status: "bogus" }, headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)).to include("error_code" => "validation_failed")
      expect(issue.reload).to be_open
    end

    it "403s for a viewer" do
      patch "/api/v1/issues/#{issue.id}", params: { status: "resolved" }, headers: viewer_headers
      expect(response).to have_http_status(:forbidden)
      expect(issue.reload).to be_open
    end
  end
end
