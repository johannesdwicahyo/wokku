# Every 5 min: enqueue DatabaseStatsCollectorJob for each
# postgres/redis service that's running. One enqueue per DB so a
# stuck SSH on one host doesn't block the rest.
class DatabaseStatsSchedulerJob < ApplicationJob
  queue_as :metrics

  def perform
    ids = DatabaseService.where(service_type: DatabaseStatsCollectorJob::COLLECTORS.keys, status: :running).pluck(:id)
    ActiveJob.perform_all_later(ids.map { |id| DatabaseStatsCollectorJob.new(id) })
  end
end
