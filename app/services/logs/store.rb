require "digest"
require "fileutils"
require "json"
require "time"
require "zlib"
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

    # ---- Read half -------------------------------------------------------

    SCAN_BUDGET_BYTES = 200 * 1024 * 1024
    LEVELS = %w[debug info warn error fatal].freeze

    Line = Data.define(:ts, :container, :process, :stream, :level, :line)
    Result = Data.define(:lines, :cursor, :truncated)

    # Newest-first search over the app's stored blocks.
    #
    # `before` is an opaque cursor "<epoch_ns>:<block_id>:<line_index>"; a
    # line's sort key is [epoch_ns, block_id, line_index] and `before` returns
    # only lines with a strictly smaller key, so equal timestamps never
    # overlap or skip across pages. `cursor` in the Result is nil when there
    # is nothing further to fetch.
    def self.search(app, from: nil, to: nil, q: nil, level: nil, process: nil, limit: 200, before: nil)
      level = nil unless LEVELS.include?(level.to_s)
      bound = parse_cursor(before)
      to = [ to, Time.at(0, bound[0], :nsec) ].compact.min if bound
      blocks = app.log_blocks
      blocks = blocks.where("started_at <= ?", to) if to
      blocks = blocks.where("ended_at >= ?", from) if from
      blocks = blocks.where("error_count > 0") if %w[error fatal].include?(level)
      needle = q.to_s.downcase.presence

      found = [] # [key, Line], newest first
      scanned = 0
      truncated = false
      last_ended = nil
      # Blocks overlap slightly, so order by ended_at: nothing in a later block
      # can be newer than that block's ended_at (+1 ms for ms-rounded columns).
      blocks.order(ended_at: :desc, id: :desc).each do |block|
        break if found.size >= limit && block.ended_at + 0.001 < found.last[1].ts
        if scanned > SCAN_BUDGET_BYTES
          truncated = true
          last_ended = block.ended_at + 0.001
          break
        end
        scanned += read_block(block) do |key, row, ts|
          next if bound && (key <=> bound) >= 0
          next if from && ts < from
          next if to && ts > to
          next if process && row["p"] != process
          next if needle && !row["m"].to_s.downcase.include?(needle)
          lvl = row["l"].presence || ::Log.detect_level(row["m"].to_s)
          next if level && lvl != level
          found << [ key, build_line(row, ts, lvl) ]
        end
        found = found.sort_by { |k, _| k }.reverse.first(limit)
      end

      if truncated
        # last_ended = newest possible line in any unscanned block, so everything
        # at/above this key is complete; drop the rest for the next page.
        edge = [ (last_ended.to_r * 1_000_000_000).to_i, "~", 0 ]
        found.select! { |k, _| (k <=> edge) >= 0 }
        return Result.new(lines: found.map(&:last), cursor: format_cursor(edge), truncated: true)
      end
      cursor = found.size >= limit ? format_cursor(found.last[0]) : nil
      Result.new(lines: found.map(&:last), cursor: cursor, truncated: false)
    end

    # Yields [key, row_hash] per line; returns decompressed bytes read.
    # Missing/corrupt files are skipped (retention can delete mid-request).
    def self.read_block(block)
      bytes = 0
      Zlib::GzipReader.open(root.join(block.path).to_s) do |gz|
        gz.each_line.with_index do |raw, idx|
          bytes += raw.bytesize
          row = JSON.parse(raw) rescue next
          next unless row.is_a?(Hash) && row["t"] && row["m"]
          t = Time.iso8601(row["t"]) rescue next
          yield [ t.to_i * 1_000_000_000 + t.nsec, block.id.to_s, idx ], row, t
        end
      end
      bytes
    rescue Errno::ENOENT, Zlib::Error
      bytes
    end
    private_class_method :read_block

    # Level falls back to Log.detect_level so flag-on matches the flag-off contract.
    def self.build_line(row, ts, level)
      Line.new(ts: ts, container: row["c"], process: row["p"], stream: row["s"],
               level: level, line: row["m"].to_s)
    end
    private_class_method :build_line

    def self.format_cursor(key) = key.join(":")
    private_class_method :format_cursor

    def self.parse_cursor(raw)
      return nil if raw.blank?
      ns, id, idx = raw.to_s.split(":", 3)
      raise ArgumentError, "bad cursor" unless ns.to_s.match?(/\A\d+\z/) && id && idx.to_s.match?(/\A\d+\z/)
      [ ns.to_i, id, idx.to_i ]
    end
    private_class_method :parse_cursor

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
