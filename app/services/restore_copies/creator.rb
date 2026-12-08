module RestoreCopies
  class Refused < StandardError; end

  # Gatekeeper for restore-to-copy: check! is the read-only refusal list,
  # start! re-checks under a source row lock and creates the `creating` copy.
  class Creator
    DISK_REFUSE_PCT = 80

    def self.check!(backup)
      source = backup.database_service
      raise Refused, "Only completed backups can be restored." unless backup.status == "completed"
      raise Refused, "Redis backups can't be restored to a copy." if source.service_type == "redis"
      raise Refused, "This backup is larger than 10 GB, too big for a temporary copy." if backup.size_bytes.to_i > DatabaseService::RESTORE_COPY_MAX_BYTES
      raise Refused, "Attach this database to an app first; the copy is shared with that app." if source.app_records.none?
      raise Refused, "The server is low on disk right now. Try again later or contact support." if (source.server.vitals || {})["disk_used_pct"].to_f >= DISK_REFUSE_PCT
      raise Refused, "This database already has a restored copy. Delete it or wait for it to expire." if source.active_restore_copy
    end

    def self.start!(backup, user:)
      source = backup.database_service
      copy = source.with_lock do
        check!(backup)
        DatabaseService.create!(
          name: "#{source.name}-restored-#{SecureRandom.hex(3)}",
          service_type: source.service_type, server: source.server, status: :creating,
          tier_name: "basic", shared: false, creator: user, restore_copy_source_id: source.id
        )
      end
      RestoreCopyJob.perform_later(copy.id, backup.id, user.id)
      copy
    end
  end
end
