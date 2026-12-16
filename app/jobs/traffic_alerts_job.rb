# Every 5 minutes (offset 1 so the bucket has closed): evaluate the traffic
# alert rules for apps with recent traffic or an open alert.
class TrafficAlertsJob < ApplicationJob
  queue_as :default

  RECENT = 15.minutes

  def perform
    now = Time.current
    recent = RequestAggregate.where("bucket_start >= ?", now - RECENT).select(:app_record_id)
    AppRecord.where(id: recent).or(AppRecord.where(id: AppTrafficAlert.open.select(:app_record_id))).find_each do |app|
      Traffic::Evaluate.call(app, now: now).each { |alert, event| deliver(app, alert, event) }
    rescue StandardError => e
      Rails.logger.warn "TrafficAlertsJob: #{app.id} failed: #{e.class}: #{e.message}"
    end
  end

  private

  def deliver(app, alert, event)
    Traffic::Notifier.call(alert, event)
  rescue StandardError => e
    Rails.logger.warn "TrafficAlertsJob: deliver #{alert.kind} #{event} #{app.id} failed: #{e.class}: #{e.message}"
  end
end
