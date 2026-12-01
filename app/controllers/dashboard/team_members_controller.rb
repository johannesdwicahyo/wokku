module Dashboard
  # Team member management — nested under /dashboard/workspaces/:workspace_id.
  # Only admins of the target workspace can invite/remove/change roles.
  # Adding someone sends a TeamInvitation; they join only once they accept.
  class TeamMembersController < BaseController
    before_action :set_workspace
    before_action :authorize_admin!

    def create
      email = params.dig(:team_membership, :email).to_s.strip.downcase
      role  = params.dig(:team_membership, :role).presence || "member"

      return redirect_with(:alert, "Invalid role.") unless TeamInvitation.roles.key?(role)

      target = User.find_by("LOWER(email) = ?", email)
      return redirect_with(:alert, "No user with that email — ask them to sign up first.") if target.nil?

      if @workspace.users.include?(target)
        return redirect_with(:notice, "#{target.email} is already in this workspace.")
      end

      return redirect_with(:alert, seat_limit_message) unless TeamInvitation.seat_available?(@workspace, target)

      TeamInvitation.invite!(team: @workspace, user: target, role: role, by: current_user, channel: "app")
      redirect_with(:notice, "Invited #{target.email} as #{role}. They join once they accept.")
    end

    def update
      membership = @workspace.team_memberships.find(params[:id])
      membership.change_role!(params.dig(:team_membership, :role).to_s, by: current_user)
      redirect_with(:notice, "Role updated to #{membership.role}.")
    rescue TeamMembership::RoleError => e
      redirect_with(:alert, e.message.start_with?("Invalid role") ? "Invalid role." : e.message)
    end

    def destroy
      membership = @workspace.team_memberships.find(params[:id])
      # Owner can't be removed from their own workspace.
      if membership.user_id == @workspace.owner_id
        return redirect_with(:alert, "Owner can't be removed. Transfer ownership first.")
      end

      removed_email = membership.user.email
      membership.destroy!
      Activity.log(user: current_user, team: @workspace, action: "team.member_removed",
                   target: nil, metadata: { channel: "app", email: removed_email })
      redirect_with(:notice, "Removed #{removed_email}.")
    end

    # Admin cancels a pending invitation.
    def revoke
      invitation = @workspace.team_invitations.open.find(params[:id])
      invitation.destroy!
      redirect_with(:notice, "Cancelled the invitation for #{invitation.user.email}.")
    end

    private

    def set_workspace
      @workspace = current_user.teams.find(params[:workspace_id])
    end

    def authorize_admin!
      ok = @workspace.team_memberships.exists?(user: current_user, role: :admin)
      return if ok
      redirect_to dashboard_workspace_path(@workspace), alert: "Admin-only."
    end

    def seat_limit_message
      "Plan includes #{@workspace.current_plan.seats_included} seat" \
      "#{'s' unless @workspace.current_plan.seats_included == 1}. " \
      "Pending invitations hold a seat. Upgrade to the Team plan to add more members (extra seats billed)."
    end

    def redirect_with(level, message)
      redirect_to dashboard_workspace_path(@workspace), level => message
    end
  end
end
