class LogDrainPolicy < ApplicationPolicy
  def index?
    team_membership.present?
  end

  def create?
    team_member_or_above?
  end

  def destroy?
    team_member_or_above?
  end

  private

  def team_membership
    record.app_record.team.team_memberships.find_by(user_id: user.id)
  end

  def team_member_or_above?
    team_membership&.role.in?(%w[member admin])
  end
end
