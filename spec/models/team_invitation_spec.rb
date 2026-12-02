# frozen_string_literal: true

require "rails_helper"

RSpec.describe TeamInvitation, type: :model do
  let(:admin)   { create(:user) }
  let(:team)    { create(:team, owner: admin).tap { |t| TeamMembership.create!(user: admin, team: t, role: :admin) } }
  let(:invitee) { create(:user) }

  def invite(role: "member") = described_class.invite!(team: team, user: invitee, role: role, by: admin, channel: "app")

  describe ".invite!" do
    it "creates a pending invitation, not a membership, emails the invitee and logs it" do
      invitation = nil
      expect { invitation = invite }.to have_enqueued_mail(TeamInvitationMailer, :invite)
      expect(team.users).not_to include(invitee)
      expect(invitation.status).to eq("pending")
      expect(invitation.token.length).to be >= 40
      expect(invitation.expires_at).to be_within(1.minute).of(14.days.from_now)
      expect(Activity.where(action: "team.member_invited", team: team).last.metadata)
        .to include("channel" => "app", "email" => invitee.email, "role" => "member")
    end

    it "re-inviting a pending invitee refreshes the same invitation" do
      first = invite
      first.update_column(:expires_at, 1.day.from_now)
      again = invite(role: "admin")
      expect(again.id).to eq(first.id)
      expect(again.reload.role).to eq("admin")
      expect(again.expires_at).to be > 13.days.from_now
      expect(team.team_invitations.count).to eq(1)
    end

    it "refreshes the other admin's row when two invites race on the unique index" do
      existing = invite
      calls = 0
      # First lookup misses (the racing insert is not visible yet), so the
      # insert hits the unique open-invitation index; the retry finds it.
      allow(described_class).to receive(:open).and_wrap_original do |m|
        (calls += 1) == 1 ? m.call.where("1 = 0") : m.call
      end
      again = invite(role: "admin")
      expect(again.id).to eq(existing.id)
      expect(again.reload.role).to eq("admin")
      expect(team.team_invitations.count).to eq(1)
    end

    it "starts a new invitation after the old one was declined" do
      invite.decline!
      expect { invite }.to change(described_class, :count).by(1)
    end
  end

  describe ".seat_available?" do
    before { cap_seats(2) }

    it "counts pending invitations against the quota" do
      expect(described_class.seat_available?(team, invitee)).to be(true)
      create(:team_invitation, team: team)
      expect(described_class.seat_available?(team, invitee)).to be(false)
    end

    it "does not count the invitee's own pending invitation or expired ones" do
      invite
      create(:team_invitation, team: team, expires_at: 1.minute.ago)
      expect(described_class.seat_available?(team, invitee)).to be(true)
    end
  end

  describe "#accept!" do
    it "creates the membership with the invited role and logs member_added" do
      invitation = invite(role: "viewer")
      invitation.accept!(channel: "app")
      expect(team.team_memberships.find_by(user: invitee).role).to eq("viewer")
      expect(invitation.reload.status).to eq("accepted")
      added = Activity.where(action: "team.member_added", team: team).last
      expect(added.user).to eq(admin)
      expect(added.metadata).to include("role" => "viewer", "accepted_by" => invitee.email)
    end

    it "re-checks seats at accept time" do
      invitation = invite
      cap_seats(1)
      expect { invitation.accept!(channel: "app") }.to raise_error(TeamInvitation::Error) { |e| expect(e.code).to eq(:seats_full) }
      expect(team.users).not_to include(invitee)
      expect(invitation.reload.status).to eq("pending")
    end

    it "refuses expired, declined and accepted invitations" do
      expired  = create(:team_invitation, team: team, expires_at: 1.minute.ago)
      declined = create(:team_invitation, team: team, declined_at: Time.current)
      accepted = create(:team_invitation, team: team, accepted_at: Time.current)
      [ expired, declined, accepted ].each do |inv|
        expect { inv.accept!(channel: "app") }.to raise_error(TeamInvitation::Error) { |e| expect(e.code).to eq(:not_pending) }
      end
      expect(expired.status).to eq("expired")
      expect(TeamMembership.where(team: team).count).to eq(1)
    end

    it "just marks it accepted when the user already joined another way" do
      invitation = invite
      TeamMembership.create!(user: invitee, team: team, role: :member)
      expect { invitation.accept!(channel: "app") }.not_to change(TeamMembership, :count)
      expect(invitation.reload.status).to eq("accepted")
    end
  end

  describe "#decline!" do
    it "marks it declined, once" do
      invitation = invite
      invitation.decline!
      expect(invitation.reload.status).to eq("declined")
      expect { invitation.decline! }.to raise_error(TeamInvitation::Error)
    end
  end
end
