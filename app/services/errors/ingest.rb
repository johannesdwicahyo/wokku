# frozen_string_literal: true

module Errors
  # Groups forwarded Sentry events into ErrorIssues. Idempotent on
  # (app_record_id, event_id); safe under concurrent batches.
  class Ingest
    KEEP_SAMPLES = 10

    def self.call(server:, lines:) = new(server, lines).call

    def initialize(server, lines)
      @server = server
      @lines = lines
      @notify = Hash.new { |h, k| h[k] = [] }
    end

    def call
      app_ids = @server.app_records.where(id: @lines.map { |l| l["app_id"] }).pluck(:id).to_set
      @lines.count { |l| app_ids.include?(l["app_id"]) && store(l) }
    ensure
      # Committed issues still notify even if a later line raised.
      @notify.each { |reason, ids| Errors::NotifyJob.perform_later(ids.uniq, reason) }
    end

    private

    def store(line)
      event = line["event"]
      return false unless event.is_a?(Hash) && event["event_id"].present?

      received = parse_time(line["received_at"]) || Time.current
      occurred = occurred_at(event) || received
      pending = Hash.new { |h, k| h[k] = [] }
      ok = ErrorIssue.transaction(requires_new: true) do
        issue, created = find_or_create_issue(line["app_id"], event, occurred)
        issue.lock!
        next false unless insert_event(issue, event, occurred, received)

        bump(issue, event, occurred, received, created, pending)
        prune(issue)
        true
      end
      pending.each { |reason, ids| @notify[reason].concat(ids) } if ok
      ok
    rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::TransactionRollbackError, ActiveRecord::LockWaitTimeout
      raise # transient: fail the batch so the agent redelivers it
    rescue StandardError => e
      # One malformed event must not stall the batch (the agent would retry it forever).
      Rails.logger.warn("errors ingest: skipped event for app #{line["app_id"]}: #{e.class}")
      false
    end

    def find_or_create_issue(app_id, event, occurred)
      fp = Fingerprint.for(event)
      row = { app_record_id: app_id, fingerprint: fp, title: Fingerprint.title(event), culprit: Fingerprint.culprit(event),
              level: event["level"], status: "open", first_seen_at: occurred, last_seen_at: occurred,
              first_release_id: release_id(app_id, event, occurred) }
      created = ErrorIssue.insert(row, unique_by: %i[app_record_id fingerprint]).rows.any?
      [ ErrorIssue.find_by!(app_record_id: app_id, fingerprint: fp), created ]
    end

    # ponytail: ON CONFLICT insert under a savepoint; a duplicate event_id skips the line.
    def insert_event(issue, event, occurred, received)
      first = !issue.error_events.exists?
      ErrorEvent.transaction(requires_new: true) do
        ErrorEvent.create!(error_issue: issue, app_record_id: issue.app_record_id, event_id: event["event_id"].to_s[0, 32],
                           occurred_at: occurred, received_at: received, release: event["release"],
                           payload: ErrorEvent.encode(event), first: first)
      end
      true
    rescue ActiveRecord::RecordNotUnique
      false
    end

    def bump(issue, event, occurred, received, created, pending)
      ErrorIssue.update_counters(issue.id, event_count: 1)
      issue.last_seen_at = [ issue.last_seen_at, occurred ].compact.max
      issue.level = event["level"] if event["level"]
      if issue.resolved? && issue.resolved_at && received > issue.resolved_at
        issue.assign_attributes(status: "open", regressed_at: received)
        pending["regressed"] << issue.id
      elsif created
        pending["new"] << issue.id
      end
      issue.save!
      ErrorIssue.connection.exec_update(
        ErrorIssue.sanitize_sql([ "INSERT INTO error_issue_days (error_issue_id, day, count) VALUES (?, ?, 1) " \
                                  "ON CONFLICT (error_issue_id, day) DO UPDATE SET count = error_issue_days.count + 1",
                                  issue.id, occurred.utc.to_date ])
      )
    end

    # Pruned rows keep their event_id as a dedupe key; only the payload goes.
    def prune(issue)
      samples = issue.error_events.where(first: false).where.not(payload: nil)
      keep = samples.order(occurred_at: :desc, created_at: :desc).limit(KEEP_SAMPLES).select(:id)
      samples.where.not(id: keep).update_all(payload: nil)
    end

    def occurred_at(event) = parse_time(event["timestamp"])

    # Anything outside 2000..tomorrow is a bad clock or a crafted value (Postgres
    # rejects far-out years), so callers fall back to received_at / now.
    def parse_time(ts)
      t = case ts
      when Numeric then Time.zone.at(ts)
      when String then Time.zone.parse(ts)
      end
      t if t && t.year >= 2000 && t <= 1.day.from_now
    rescue ArgumentError, RangeError
      nil
    end

    def release_id(app_id, event, at)
      releases = Release.where(app_record_id: app_id)
      if (m = event["release"].to_s.match(/\Av(\d+)\z/))
        found = releases.find_by(version: m[1].to_i)&.id
        return found if found
      end
      releases.where(created_at: ..at).order(created_at: :desc).pick(:id)
    end
  end
end
