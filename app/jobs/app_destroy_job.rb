# App deletion runs here, not in the request: stack.remove waits on the host
# (often tens of seconds) and kamal-proxy cuts responses at ~30 s, so the
# dashboard showed a 504 while the delete was still finishing. Each step is
# reported live to the dashboard through Apps::DeletionProgress.
class AppDestroyJob < ApplicationJob
  queue_as :default

  # A deploy or op that started after the request was accepted: wait it out.
  retry_on ::Lifecycle::Ops::Busy, wait: 1.minute, attempts: 15 do |job, _error|
    Apps::DeletionProgress.load(job.arguments.first)&.finish!(:failed)
  end

  # A failed stack teardown retries this many times in all; the last attempt
  # deletes anyway (Sentry names the possibly orphaned services), so a dead
  # host can never make an app undeletable.
  TEARDOWN_ATTEMPTS = 3
  TEARDOWN_RETRY_WAIT = 1.minute

  def perform(app_id, attempt = 1)
    app = AppRecord.find_by(id: app_id)
    return unless app # already gone (double click, retry)

    progress = Apps::DeletionProgress.load(app_id) || Apps::DeletionProgress.start!(app)
    ::Apps::Destroyer.call(app, progress: progress, strict_teardown: attempt < TEARDOWN_ATTEMPTS)
                     .warnings.each { |w| Rails.logger.warn(w) }
    progress.finish!(:done)
  rescue ::Lifecycle::Ops::Busy
    raise # retry_on
  rescue ::Apps::Destroyer::TeardownFailed => e
    Rails.logger.warn("AppDestroyJob: attempt #{attempt}/#{TEARDOWN_ATTEMPTS}: #{e.message}")
    self.class.set(wait: TEARDOWN_RETRY_WAIT).perform_later(app_id, attempt + 1)
  rescue StandardError
    progress&.finish!(:failed)
    raise
  end
end
