# frozen_string_literal: true

require "rails_helper"

RSpec.describe "API::V1::TeamMembersController", type: :request do
  let(:user) { users(:one) }
  let(:team) { teams(:one) }
  let(:plain_token) { api_v1_token_for(user) }
  let(:headers) { { "Authorization" => "Bearer #{plain_token}" } }

  it "index returns team memberships" do
    get "/api/v1/teams/#{team.id}/members", headers: headers
    expect(response).to have_http_status(:success)
    body = JSON.parse(response.body)
    expect(body.any? { |m| m["email"] == user.email }).to be_truthy
  end

  it "create invites an existing user (202) instead of adding them" do
    new_user = User.create!(email: "newmember@example.com", password: "password123456")
    expect {
      post "/api/v1/teams/#{team.id}/members",
        params: { email: "NewMember@example.com", role: "member" },
        headers: headers
    }.to have_enqueued_mail(TeamInvitationMailer, :invite)
    expect(response).to have_http_status(:accepted)
    invitation = team.team_invitations.sole
    expect(JSON.parse(response.body)).to eq(
      "invitation_id" => invitation.id, "email" => new_user.email, "role" => "member",
      "status" => "pending", "expires_at" => invitation.expires_at.as_json
    )
    expect(team.users).not_to include(new_user)
    expect(Activity.where(action: "team.member_invited").last.metadata).to include("channel" => "api")
  end

  it "create returns 404 when user email does not exist" do
    post "/api/v1/teams/#{team.id}/members",
      params: { email: "nobody@example.com", role: "member" },
      headers: headers
    expect(response).to have_http_status(:not_found)
  end

  it "create returns 422 for an existing member" do
    post "/api/v1/teams/#{team.id}/members",
      params: { email: user.email, role: "member" },
      headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(TeamInvitation.count).to eq(0)
  end

  it "create returns 422 for an invalid role" do
    post "/api/v1/teams/#{team.id}/members", params: { email: users(:two).email, role: "owner" }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "create returns 422 quota_exceeded when pending invitations fill the seats" do
    cap_seats(2)
    create(:team_invitation, team: team)
    post "/api/v1/teams/#{team.id}/members", params: { email: users(:two).email }, headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(JSON.parse(response.body)["error_code"]).to eq("quota_exceeded")
  end

  it "create is refused for a read-only token" do
    ro = { "Authorization" => "Bearer #{api_v1_token_for(user, scope: 'read')}" }
    post "/api/v1/teams/#{team.id}/members", params: { email: users(:two).email }, headers: ro
    expect(response).to have_http_status(:forbidden)
    expect(TeamInvitation.count).to eq(0)
  end

  it "create is refused for a non-admin member" do
    TeamMembership.create!(user: users(:two), team: team, role: :member)
    other = User.create!(email: "third@example.com", password: "password123456")
    post "/api/v1/teams/#{team.id}/members", params: { email: other.email },
      headers: { "Authorization" => "Bearer #{api_v1_token_for(users(:two))}" }
    expect(response).to have_http_status(:forbidden)
  end

  it "destroy removes a team membership" do
    new_user = User.create!(email: "drop@example.com", password: "password123456")
    tm = TeamMembership.create!(user: new_user, team: team, role: :member)

    expect {
      delete "/api/v1/teams/#{team.id}/members/#{tm.id}", headers: headers
    }.to change { team.team_memberships.count }.by(-1)
    expect(response).to have_http_status(:success)
  end

  describe "foreign team" do
    let(:owner) { User.create!(email: "tm-foreign@example.com", password: "password123456") }
    let(:foreign_team) { Team.create!(name: "tm-foreign", owner: owner).tap { |t| TeamMembership.create!(user: owner, team: t, role: :admin) } }

    it "index returns 404 for a team the caller is not in" do
      get "/api/v1/teams/#{foreign_team.id}/members", headers: headers
      expect(response).to have_http_status(:not_found)
    end

    it "destroy returns 404 and keeps the membership for a foreign team" do
      tm = foreign_team.team_memberships.first
      delete "/api/v1/teams/#{foreign_team.id}/members/#{tm.id}", headers: headers
      expect(response).to have_http_status(:not_found)
      expect(TeamMembership.exists?(tm.id)).to be(true)
    end
  end
end
