# frozen_string_literal: true

FactoryBot.define do
  factory :log_block do
    association :app_record
    server { app_record.server }
    started_at { 2.minutes.ago }
    ended_at { 1.minute.ago }
    line_count { 10 }
    error_count { 0 }
    bytes { 512 }
    sequence(:path) { |n| "logs/app/2026-12-12/#{n}.ndjson.gz" }
    sequence(:sha256) { |n| n.to_s(16).rjust(64, "0") }
  end
end
