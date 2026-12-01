# An admin's invitation for an existing user to join a team. Nobody is
# added to a team without saying yes: the membership is created only when
# the invitee accepts (signed in as themselves). Pending invitations hold
# a seat, so the seat check counts them at invite time and again at accept.
class TeamInvitation < ApplicationRecord
  EXPIRY = 14.days

  belongs_to :team
  belongs_to :user
  belongs_to :invited_by, class_name: "User"

  enum :role, { viewer: 0, member: 1, admin: 2 }

  scope :open,    -> { where(accepted_at: nil, declined_at: nil) }
  scope :pending, -> { open.where("team_invitations.expires_at > ?", Time.current) }

  before_validation { self.token ||= SecureRandom.urlsafe_base64(32) }
  validates :token, presence: true

  # code: :not_pending (expired/answered) or :seats_full.
  class Error < StandardError
    attr_reader :code
    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  # Creates the invitation, or refreshes the open one (role, inviter,
  # expiry), and emails the invitee. Callers check membership and seats.
  def self.invite!(team:, user:, role:, by:, channel:)
    invitation = team.team_invitations.open.find_or_initialize_by(user: user)
    invitation.update!(role: role, invited_by: by, expires_at: EXPIRY.from_now)
    TeamInvitationMailer.with(invitation: invitation).invite.deliver_later
    Activity.log(user: by, team: team, action: "team.member_invited", target: user,
                 metadata: { channel: channel, email: user.email, role: invitation.role })
    invitation
  end

  # Team plan quota is INFINITY (overage seats billed); other plans
  # hard-cap at seats_included. Members plus pending invitations (other than this invitee's own, which
  # a re-invite replaces) must fit the plan's seat quota.
  def self.seat_available?(team, invitee)
    pending = team.team_invitations.pending.where.not(user_id: invitee.id).count
    team.users.count + pending + 1 <= Wokku.config.plan_enforcer.quota(team, :seats)
  end

  def pending?
    accepted_at.nil? && declined_at.nil? && expires_at > Time.current
  end

  def status
    return "accepted" if accepted_at
    return "declined" if declined_at
    expires_at > Time.current ? "pending" : "expired"
  end

  def accept!(channel:)
    with_lock do
      raise Error.new(:not_pending, "This invitation has expired or was already answered.") unless pending?
      unless team.users.exists?(user.id)
        if team.users.count + 1 > Wokku.config.plan_enforcer.quota(team, :seats)
          raise Error.new(:seats_full, "#{team.name} has no free seats right now. Ask an admin of the workspace to free a seat or upgrade the plan.")
        end
        TeamMembership.create!(user: user, team: team, role: role)
      end
      update!(accepted_at: Time.current)
    end
    Activity.log(user: user, team: team, action: "team.member_added", target: user,
                 metadata: { channel: channel, email: user.email, role: role })
    self
  end

  def decline!
    with_lock do
      raise Error.new(:not_pending, "This invitation has expired or was already answered.") unless pending?
      update!(declined_at: Time.current)
    end
    self
  end
end
