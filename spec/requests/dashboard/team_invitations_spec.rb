# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dashboard::TeamInvitations", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:admin)      { users(:one) }
  let(:invitee)    { users(:two) }
  let(:team)       { teams(:one) }
  let!(:invitation) { create(:team_invitation, team: team, user: invitee, invited_by: admin, role: :viewer) }

  before { sign_in invitee }

  it "lists the invitee's pending invitations on the workspaces page" do
    get dashboard_workspaces_path
    expect(response.body).to include("pending invitations", team.name, admin.email,
                                     accept_dashboard_team_invitation_path(invitation))
  end

  it "shows the invitation card in Indonesian for an Indonesian user" do
    invitee.update!(locale: "id")
    get dashboard_workspaces_path
    expect(response.body).to include("undangan menunggu", "mengundang kamu sebagai viewer", "Terima", "Tolak")
  end

  it "accepting joins the team with the invited role" do
    post accept_dashboard_team_invitation_path(invitation)
    expect(team.team_memberships.find_by(user: invitee).role).to eq("viewer")
    expect(invitation.reload.status).to eq("accepted")
    follow_redirect!
    expect(response.body).to include("You joined #{team.name}.")
  end

  it "declining leaves the team untouched" do
    delete dashboard_team_invitation_path(invitation)
    expect(invitation.reload.status).to eq("declined")
    expect(team.users).not_to include(invitee)
  end

  it "refuses an expired invitation with a friendly alert" do
    invitation.update_column(:expires_at, 1.minute.ago)
    post accept_dashboard_team_invitation_path(invitation)
    expect(team.users).not_to include(invitee)
    follow_redirect!
    expect(response.body).to include("expired or was already answered")
  end

  it "refuses to decline an answered invitation" do
    invitation.update!(accepted_at: Time.current)
    delete dashboard_team_invitation_path(invitation)
    expect(flash[:alert]).to include("expired or was already answered")
  end

  it "refuses when the team filled up since the invite" do
    cap_seats(1)
    post accept_dashboard_team_invitation_path(invitation)
    expect(team.users).not_to include(invitee)
    expect(flash[:alert]).to include("no free seats")
  end

  it "is a 404 for someone else's invitation" do
    sign_out invitee
    sign_in admin
    post accept_dashboard_team_invitation_path(invitation)
    expect(response).to have_http_status(:not_found)
    expect(team.users).not_to include(invitee)
  end
end
