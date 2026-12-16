# frozen_string_literal: true

FactoryBot.define do
  factory :app_traffic_alert do
    association :app_record
    kind { "errors_high" }
    opened_at { Time.current }
    trigger { {} }
  end
end
