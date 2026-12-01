require "rails_helper"

RSpec.describe "Dashboard::TeamMembers (PR C2)", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:owner)      { users(:one) }
  let(:team_plan)  { Plan.find_by!(key: "team") }
  let(:solo_plan)  { Plan.find_by!(key: "solo") }
  let!(:workspace) do
    Team.create!(name: "Agency X", owner: owner, kind: :org, slug: "agency-x", plan: team_plan).tap do |t|
      TeamMembership.create!(user: owner, team: t, role: :admin)
    end
  end

  let(:existing_member) { users(:two) }

  before { sign_in owner }

  describe "POST /dashboard/workspaces/:id/members (invite)" do
    def invite(email = existing_member.email, role: "member")
      post dashboard_workspace_team_members_path(workspace), params: { team_membership: { email: email, role: role } }
    end

    it "invites an existing user instead of adding them, and emails them" do
      expect { invite }.to have_enqueued_mail(TeamInvitationMailer, :invite)
        .and change { workspace.team_invitations.count }.by(1)
      expect(workspace.users).not_to include(existing_member)
      expect(workspace.team_invitations.last).to have_attributes(user_id: existing_member.id, role: "member", invited_by_id: owner.id)
      follow_redirect!
      expect(response.body).to include("They join once they accept")
    end

    it "re-inviting a pending invitee refreshes the invitation" do
      invite
      expect { invite(role: "admin") }.not_to change { workspace.team_invitations.count }
      expect(workspace.team_invitations.last.role).to eq("admin")
    end

    it "rejects unknown email with a clear alert" do
      expect { invite("nobody@nowhere.test") }.not_to change(TeamInvitation, :count)
      follow_redirect!
      expect(response.body).to include("ask them to sign up first")
    end

    it "rejects an invalid role" do
      expect { invite(role: "owner") }.not_to change(TeamInvitation, :count)
      follow_redirect!
      expect(response.body).to include("Invalid role.")
    end

    it "is a no-op notice for an existing member" do
      TeamMembership.create!(user: existing_member, team: workspace, role: :member)
      expect { invite(role: "admin") }.not_to change(TeamInvitation, :count)
      follow_redirect!
      expect(response.body).to include("already in this workspace")
    end

    it "counts pending invitations against the seat limit" do
      cap_seats(2)
      create(:team_invitation, team: workspace)
      expect { invite }.not_to change(TeamInvitation, :count)
      follow_redirect!
      expect(response.body).to include("Pending invitations hold a seat")
    end

    context "on the Team plan past seats_included" do
      it "allows the invite (overage will be billed)" do
        # Fill up to seats_included (3): owner + 2 more.
        2.times do |i|
          extra = User.create!(email: "extra-#{i}-#{SecureRandom.hex(2)}@test", password: "supersecret123")
          TeamMembership.create!(user: extra, team: workspace, role: :member)
        end
        expect(workspace.team_memberships.count).to eq(team_plan.seats_included)
        expect { invite }.to change { workspace.team_invitations.count }.by(1)
      end
    end
  end

  describe "DELETE /dashboard/workspaces/:id/invitations/:iid (revoke)" do
    let!(:invitation) { create(:team_invitation, team: workspace, user: existing_member, invited_by: owner) }

    it "lists pending invitations on the workspace page with a cancel action" do
      get dashboard_workspace_path(workspace)
      expect(response.body).to include("pending invitations", existing_member.email,
                                       dashboard_workspace_team_invitation_path(workspace, invitation))
    end

    it "lets an admin cancel it" do
      expect { delete dashboard_workspace_team_invitation_path(workspace, invitation) }
        .to change(TeamInvitation, :count).by(-1)
    end
  end

  describe "PATCH /dashboard/workspaces/:id/members/:mid (update role)" do
    let!(:membership) { TeamMembership.create!(user: existing_member, team: workspace, role: :member) }

    it "promotes a member to admin" do
      patch dashboard_workspace_team_member_path(workspace, membership),
            params: { team_membership: { role: "admin" } }
      expect(membership.reload.role).to eq("admin")
    end

    it "stops the last admin from self-demoting" do
      owner_membership = workspace.team_memberships.find_by(user: owner)
      patch dashboard_workspace_team_member_path(workspace, owner_membership),
            params: { team_membership: { role: "member" } }
      expect(owner_membership.reload.role).to eq("admin")
      follow_redirect!
      expect(response.body).to include("last admin")
    end
  end

  describe "DELETE /dashboard/workspaces/:id/members/:mid (remove)" do
    let!(:membership) { TeamMembership.create!(user: existing_member, team: workspace, role: :member) }

    it "removes a non-owner member" do
      expect {
        delete dashboard_workspace_team_member_path(workspace, membership)
      }.to change { workspace.team_memberships.count }.by(-1)
    end

    it "blocks removing the owner" do
      owner_membership = workspace.team_memberships.find_by(user: owner)
      expect {
        delete dashboard_workspace_team_member_path(workspace, owner_membership)
      }.not_to change { workspace.team_memberships.count }
    end
  end

  describe "non-admin access" do
    let(:non_admin) { existing_member }
    before do
      TeamMembership.create!(user: non_admin, team: workspace, role: :member)
      sign_out owner
      sign_in non_admin
    end

    it "cannot cancel an invitation" do
      invitation = create(:team_invitation, team: workspace)
      expect { delete dashboard_workspace_team_invitation_path(workspace, invitation) }.not_to change(TeamInvitation, :count)
      expect(response).to redirect_to(dashboard_workspace_path(workspace))
    end

    it "sees pending invitations without a cancel action" do
      invitation = create(:team_invitation, team: workspace)
      get dashboard_workspace_path(workspace)
      expect(response.body).to include(invitation.user.email)
      expect(response.body).not_to include(dashboard_workspace_team_invitation_path(workspace, invitation))
    end

    it "redirects with admin-only alert on add attempt" do
      post dashboard_workspace_team_members_path(workspace),
           params: { team_membership: { email: "x@y.test" } }
      expect(response).to redirect_to(dashboard_workspace_path(workspace))
      follow_redirect!
      expect(response.body).to include("Admin-only")
    end
  end
end
