# Payloads are team-private: only the app's team may read; members and above may change status.
class ErrorIssuePolicy < ApplicationPolicy
  def index? = membership.present?
  def show? = index?
  def update? = membership&.role.in?(%w[member admin]) || false

  private

  def membership
    record.app_record.team.team_memberships.find_by(user_id: user.id)
  end
end
