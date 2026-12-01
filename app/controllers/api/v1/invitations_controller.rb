module Api
  module V1
    # The caller's own team invitations. Someone else's is a 404.
    class InvitationsController < BaseController
      def index
        invitations = current_user.team_invitations.pending.includes(:team, :invited_by).order(:created_at)
        render json: invitations.map { |i| invitation_json(i) }
      end

      def accept
        respond { |i| i.accept!(channel: "api") }
      end

      def decline
        respond(&:decline!)
      end

      private

      def respond
        invitation = current_user.team_invitations.find(params[:id])
        render json: invitation_json(yield(invitation))
      rescue TeamInvitation::Error => e
        render_api_error(e.code == :seats_full ? :quota_exceeded : :invitation_not_pending, message: e.message)
      end

      def invitation_json(i)
        { id: i.id, team_id: i.team_id, team_name: i.team.name, role: i.role, status: i.status,
          invited_by: i.invited_by.email, expires_at: i.expires_at }
      end
    end
  end
end
