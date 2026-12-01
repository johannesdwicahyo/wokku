# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API::V1::Invitations", type: :request do
  let(:admin)   { users(:one) }
  let(:invitee) { users(:two) }
  let(:team)    { teams(:one) }
  let!(:invitation) { create(:team_invitation, team: team, user: invitee, invited_by: admin, role: :admin) }
  let(:headers) { { "Authorization" => "Bearer #{api_v1_token_for(invitee)}" } }

  def body = JSON.parse(response.body)

  it "lists only the caller's pending invitations" do
    create(:team_invitation, team: team, user: invitee, invited_by: admin, declined_at: Time.current)
    create(:team_invitation, team: team, invited_by: admin)
    get "/api/v1/invitations", headers: headers
    expect(response).to have_http_status(:ok)
    expect(body).to eq([ { "id" => invitation.id, "team_id" => team.id, "team_name" => team.name, "role" => "admin",
                           "status" => "pending", "invited_by" => admin.email, "expires_at" => invitation.expires_at.as_json } ])
  end

  it "accept joins the team with the invited role" do
    post "/api/v1/invitations/#{invitation.id}/accept", headers: headers
    expect(response).to have_http_status(:ok)
    expect(body["status"]).to eq("accepted")
    expect(team.team_memberships.find_by(user: invitee).role).to eq("admin")
    expect(Activity.where(action: "team.member_added").last.metadata).to include("channel" => "api")
  end

  it "decline marks it declined" do
    post "/api/v1/invitations/#{invitation.id}/decline", headers: headers
    expect(response).to have_http_status(:ok)
    expect(body["status"]).to eq("declined")
    expect(team.users).not_to include(invitee)
  end

  it "accept by another user is a 404" do
    post "/api/v1/invitations/#{invitation.id}/accept", headers: { "Authorization" => "Bearer #{api_v1_token_for(admin)}" }
    expect(response).to have_http_status(:not_found)
    expect(team.users).not_to include(invitee)
  end

  it "accept of an expired invitation is a 409" do
    invitation.update_column(:expires_at, 1.minute.ago)
    post "/api/v1/invitations/#{invitation.id}/accept", headers: headers
    expect(response).to have_http_status(:conflict)
    expect(body["error_code"]).to eq("invitation_not_pending")
  end

  it "accept when the team filled up is quota_exceeded" do
    cap_seats(1)
    post "/api/v1/invitations/#{invitation.id}/accept", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body["error_code"]).to eq("quota_exceeded")
  end

  it "a read-only token can list but not accept or decline" do
    ro = { "Authorization" => "Bearer #{api_v1_token_for(invitee, scope: 'read')}" }
    get "/api/v1/invitations", headers: ro
    expect(response).to have_http_status(:ok)
    %w[accept decline].each do |verb|
      post "/api/v1/invitations/#{invitation.id}/#{verb}", headers: ro
      expect(response).to have_http_status(:forbidden)
    end
    expect(invitation.reload.status).to eq("pending")
  end
end
