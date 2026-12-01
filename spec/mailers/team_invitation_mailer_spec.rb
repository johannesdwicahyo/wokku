# frozen_string_literal: true

require "rails_helper"

RSpec.describe TeamInvitationMailer, type: :mailer do
  let(:inviter)    { create(:user, email: "boss@example.com") }
  let(:team)       { create(:team, name: "Agency Y", owner: inviter) }
  let(:invitation) { create(:team_invitation, team: team, invited_by: inviter, user: invitee, role: :admin) }

  context "for an English-speaking invitee" do
    let(:invitee) { create(:user, locale: "en") }

    it "invites by email and links to the workspaces page, never a one-click accept" do
      mail = described_class.with(invitation: invitation).invite
      expect(mail.to).to eq([ invitee.email ])
      expect(mail.subject).to eq("boss@example.com invited you to Agency Y on Wokku")
      body = mail.body.encoded
      expect(body).to include("join Agency Y as admin", "/dashboard/workspaces")
      expect(body).not_to include(invitation.token, "/accept")
    end
  end

  context "for an Indonesian-speaking invitee" do
    let(:invitee) { create(:user, locale: "id") }

    it "uses the invitee's locale" do
      mail = described_class.with(invitation: invitation).invite
      expect(mail.subject).to eq("boss@example.com mengundang kamu ke Agency Y di Wokku")
      expect(mail.body.encoded).to include("Lihat undangan")
    end
  end
end
