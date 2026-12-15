# frozen_string_literal: true

FactoryBot.define do
  factory :release do
    association :app_record
  end
end
