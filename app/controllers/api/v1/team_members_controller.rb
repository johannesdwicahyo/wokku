module Api
  module V1
    class TeamMembersController < BaseController
      before_action :set_team

      def index
        memberships = @team.team_memberships.includes(:user)
        authorize memberships.first || TeamMembership.new(team: @team)
        render json: memberships.map { |m|
          { id: m.id, user_id: m.user_id, email: m.user.email, role: m.role }
        }
      end

      # Sends an invitation; the user joins only once they accept it
      # (POST /invitations/:id/accept).
      def create
        authorize TeamMembership.new(team: @team)
        role = (params[:role].presence || "member").to_s
        return render_api_error(:validation_failed, message: "Invalid role. Use one of: #{TeamInvitation.roles.keys.join(', ')}.") unless TeamInvitation.roles.key?(role)

        user = User.find_by("LOWER(email) = ?", params[:email].to_s.strip.downcase)
        return render_api_error(:not_found, message: "User not found") if user.nil?
        return render_api_error(:validation_failed, message: "#{user.email} is already a member") if @team.users.exists?(user.id)
        return render_api_error(:quota_exceeded, message: "No free seats on this team's plan (pending invitations hold a seat)") unless TeamInvitation.seat_available?(@team, user)

        invitation = TeamInvitation.invite!(team: @team, user: user, role: role, by: current_user, channel: "api")
        render json: { invitation_id: invitation.id, email: user.email, role: invitation.role,
                       status: invitation.status, expires_at: invitation.expires_at }, status: :accepted
      end

      def update
        membership = @team.team_memberships.find(params[:id])
        authorize membership
        membership.change_role!(params[:role].to_s, by: current_user)
        render json: { id: membership.id, user_id: membership.user_id, email: membership.user.email, role: membership.role }
      rescue TeamMembership::RoleError => e
        render_api_error(:validation_failed, message: e.message)
      end

      def destroy
        membership = @team.team_memberships.find(params[:id])
        authorize membership
        membership.destroy!
        render json: { message: "Member removed" }
      end

      private

      def set_team
        @team = policy_scope(Team).find(params[:team_id])
      end
    end
  end
end
