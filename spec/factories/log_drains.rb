# frozen_string_literal: true

FactoryBot.define do
  factory :log_drain do
    association :app_record
    kind { "https" }
    url { "https://in.logs.example.com/ingest" }
    token { "drain-token" }
  end
end
