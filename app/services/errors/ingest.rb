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
      stored = @lines.count { |l| app_ids.include?(l["app_id"]) && store(l) }
      @notify.each { |reason, ids| Errors::NotifyJob.perform_later(ids.uniq, reason) }
      stored
    end

    private

    def store(line)
      event = line["event"]
      return false unless event.is_a?(Hash) && event["event_id"].present?

      received = Time.zone.parse(line["received_at"].to_s) || Time.current
      occurred = occurred_at(event) || received
      ErrorIssue.transaction do
        issue, created = find_or_create_issue(line["app_id"], event, occurred)
        issue.lock!
        next false unless insert_event(issue, event, occurred, received)

        bump(issue, event, occurred, received, created)
        prune(issue)
        true
      end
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

    def bump(issue, event, occurred, received, created)
      ErrorIssue.update_counters(issue.id, event_count: 1)
      issue.last_seen_at = [ issue.last_seen_at, occurred ].compact.max
      issue.level = event["level"] if event["level"]
      if issue.resolved? && issue.resolved_at && received > issue.resolved_at
        issue.assign_attributes(status: "open", regressed_at: received)
        @notify["regressed"] << issue.id
      elsif created
        @notify["new"] << issue.id
      end
      issue.save!
      ErrorIssue.connection.exec_update(
        ErrorIssue.sanitize_sql([ "INSERT INTO error_issue_days (error_issue_id, day, count) VALUES (?, ?, 1) " \
                                  "ON CONFLICT (error_issue_id, day) DO UPDATE SET count = error_issue_days.count + 1",
                                  issue.id, occurred.utc.to_date ])
      )
    end

    def prune(issue)
      keep = issue.error_events.where(first: false).order(occurred_at: :desc, created_at: :desc).limit(KEEP_SAMPLES).select(:id)
      issue.error_events.where(first: false).where.not(id: keep).delete_all
    end

    def occurred_at(event)
      ts = event["timestamp"]
      case ts
      when Numeric then Time.zone.at(ts)
      when String then Time.zone.parse(ts)
      end
    rescue ArgumentError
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
