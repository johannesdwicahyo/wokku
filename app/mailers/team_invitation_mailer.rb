class TeamInvitationMailer < ApplicationMailer
  # Tells an existing user they were invited to a team. Links to the
  # dashboard's workspaces page, never a one-click accept: accepting
  # requires being signed in as the invitee.
  def invite
    @invitation = params[:invitation]
    @team       = @invitation.team
    @inviter    = @invitation.invited_by
    @url        = dashboard_workspaces_url(host: host)
    user = @invitation.user
    I18n.with_locale(user.locale.presence || I18n.default_locale) do
      mail(to: user.email, subject: t("team_invitation_mailer.invite.subject", inviter: @inviter.email, team: @team.name))
    end
  end

  private

  def host
    ENV.fetch("APP_URL", "https://wokku.cloud").sub(%r{\Ahttps?://}, "")
  end
end
