# frozen_string_literal: true

FactoryBot.define do
  factory :team_invitation do
    association :team
    association :user
    association :invited_by, factory: :user
    role { :member }
    expires_at { TeamInvitation::EXPIRY.from_now }
  end
end
