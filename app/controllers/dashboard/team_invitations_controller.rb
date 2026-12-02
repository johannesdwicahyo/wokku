module Dashboard
  # The signed-in invitee answers their own team invitations. Someone
  # else's invitation is a 404.
  class TeamInvitationsController < BaseController
    before_action :set_invitation

    def accept
      @invitation.accept!(channel: "app")
      redirect_to dashboard_workspaces_path, notice: t("dashboard.workspaces.invitations.joined", team: @invitation.team.name)
    rescue TeamInvitation::Error => e
      redirect_to dashboard_workspaces_path, alert: e.message
    end

    def destroy
      @invitation.decline!
      redirect_to dashboard_workspaces_path, notice: t("dashboard.workspaces.invitations.declined", team: @invitation.team.name)
    rescue TeamInvitation::Error => e
      redirect_to dashboard_workspaces_path, alert: e.message
    end

    private

    def set_invitation
      @invitation = current_user.team_invitations.find(params[:id])
    end
  end
end
