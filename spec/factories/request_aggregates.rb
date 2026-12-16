# frozen_string_literal: true

FactoryBot.define do
  factory :request_aggregate do
    association :app_record
    bucket_start { RequestAggregate.bucket_for(Time.current) }
    duration_buckets { Array.new(12, 0) }
  end
end
