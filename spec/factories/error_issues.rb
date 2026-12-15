# frozen_string_literal: true

FactoryBot.define do
  factory :error_issue do
    association :app_record
    sequence(:fingerprint) { |n| Digest::SHA256.hexdigest("issue-#{n}") }
    title { "RuntimeError: boom" }
    culprit { "app/models/thing.rb in call" }
    level { "error" }
    first_seen_at { 1.hour.ago }
    last_seen_at { Time.current }
    event_count { 1 }
  end

  factory :error_event do
    association :error_issue
    app_record { error_issue.app_record }
    sequence(:event_id) { |n| n.to_s(16).rjust(32, "0") }
    occurred_at { Time.current }
    received_at { Time.current }
    payload { ErrorEvent.encode({ "message" => "boom" }) }
  end

  factory :error_issue_day do
    association :error_issue
    day { Date.current }
    count { 1 }
  end
end
