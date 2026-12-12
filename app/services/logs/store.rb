require "digest"
require "fileutils"
require "tempfile"

module Logs
  # Write half of the control-plane log block store. Files live under
  # `root`; log_blocks.path is relative to it.
  module Store
    MAX_BYTES = 8 * 1024 * 1024
    class TooLarge < StandardError; end
    class ShaMismatch < StandardError; end

    def self.root
      Pathname.new(ENV["WOKKU_LOGS_STORE"].presence || Rails.root.join("storage/logs"))
    end

    # Streams `io` to a temp file next to its destination while hashing, then
    # renames into place once the sha matches. Returns [status, LogBlock|nil].
    def self.ingest!(server:, app_name:, started_at:, ended_at:, line_count:, error_count:, sha256:, io:)
      app = server.app_records.find_by(name: app_name)
      return [ :unknown_app, nil ] unless app

      existing = LogBlock.find_by(server_id: server.id, app_record_id: app.id, started_at: started_at, sha256: sha256)
      return [ :duplicate, existing ] if existing

      rel = File.join(app.id.to_s, started_at.utc.strftime("%Y-%m-%d"),
                      "#{(started_at.to_f * 1000).round}-#{(ended_at.to_f * 1000).round}-#{sha256[0, 8]}.ndjson.gz")
      final = root.join(rel)
      FileUtils.mkdir_p(final.dirname)
      tmp = Tempfile.new([ ".ingest", ".part" ], final.dirname.to_s, binmode: true)
      begin
        digest = Digest::SHA256.new
        size = 0
        while (chunk = io.read(64 * 1024))
          size += chunk.bytesize
          raise TooLarge if size > MAX_BYTES
          digest << chunk
          tmp.write(chunk)
        end
        tmp.close
        raise ShaMismatch unless digest.hexdigest == sha256

        File.rename(tmp.path, final)
        begin
          block = LogBlock.create!(app_record: app, server: server, started_at: started_at, ended_at: ended_at,
                                   line_count: line_count, error_count: error_count, bytes: size,
                                   path: rel, sha256: sha256)
        rescue ActiveRecord::RecordNotUnique
          # Lost a race; the winner wrote identical bytes to the same path, so keep the file.
          return [ :duplicate, LogBlock.find_by(server_id: server.id, app_record_id: app.id, started_at: started_at, sha256: sha256) ]
        rescue StandardError
          # Never leave a final file without a row; the request 5xx's and the host retries.
          FileUtils.rm_f(final)
          raise
        end
        [ :created, block ]
      ensure
        tmp.close!
      end
    end
  end
end
