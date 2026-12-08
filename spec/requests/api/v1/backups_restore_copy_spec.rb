# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API::V1 backups restore_copy", type: :request do
  let(:database) { database_services(:one) }
  let(:team) { app_records(:one).team }
  let(:member) { create(:user).tap { |u| create(:team_membership, user: u, team: team, role: :member) } }
  let(:headers) { { "Authorization" => "Bearer #{api_v1_token_for(member)}" } }
  let(:destination) do
    database.server.create_backup_destination!(enabled: true, provider: "r2", bucket: "b", access_key_id: "AK", secret_access_key: "SK")
  end
  let(:backup) { database.backups.create!(backup_destination: destination, status: "completed", s3_key: "k/x.gz") }
  let(:path) { "/api/v1/databases/#{database.id}/backups/#{backup.id}/restore_copy" }

  it "starts a copy and answers 202 naming the app" do
    copy = instance_double(DatabaseService, id: 42, name: "db-restored-abc", status: "creating")
    allow(RestoreCopies::Creator).to receive(:start!).with(backup, user: member).and_return(copy)
    app_name = database.app_records.first&.name

    post path, headers: headers

    expect(response).to have_http_status(:accepted)
    body = JSON.parse(response.body)
    expect(body["copy"]).to eq("id" => 42, "name" => "db-restored-abc", "status" => "creating")
    expect(body["message"]).to eq("Restoring into a temporary copy. It appears as RESTORED_DATABASE_URL on #{app_name} in a few minutes and is deleted after 24 hours.")
  end

  it "422s with restore_copy_refused and the refusal message" do
    allow(RestoreCopies::Creator).to receive(:start!).and_raise(RestoreCopies::Refused, "Redis backups can't be restored to a copy.")
    post path, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    body = JSON.parse(response.body)
    expect(body["error_code"]).to eq("restore_copy_refused")
    expect(body["error"]).to eq("Redis backups can't be restored to a copy.")
  end

  it "403s for a viewer" do
    viewer = create(:user).tap { |u| create(:team_membership, user: u, team: team, role: :viewer) }
    allow(RestoreCopies::Creator).to receive(:start!)
    post path, headers: { "Authorization" => "Bearer #{api_v1_token_for(viewer)}" }
    expect(response).to have_http_status(:forbidden)
    expect(RestoreCopies::Creator).not_to have_received(:start!)
  end

  it "404s for another team's database" do
    post "/api/v1/databases/#{database_services(:two).id}/backups/#{backup.id}/restore_copy", headers: headers
    expect(response).to have_http_status(:not_found)
  end
end
