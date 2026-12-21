class DnsVerificationSchedulerJob < ApplicationJob
  def perform
    return if scheduler_saturated?("DnsVerificationJob", cap: 200)

    ActiveJob.perform_all_later(Domain.where(dns_verified: false).pluck(:id).map { |id| DnsVerificationJob.new(id) })
  end
end
