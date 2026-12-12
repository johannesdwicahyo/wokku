require "stringio"
require "zlib"

namespace :wokku do
  namespace :logs do
    # One-off: convert per-line `logs` rows into gzip NDJSON blocks (one per UTC
    # minute) via Logs::Store.ingest!, so history is continuous at cutover.
    # Idempotent (same bytes => same sha => :duplicate). DRY_RUN=1 writes nothing.
    # UNTIL=<iso8601> (required unless DRY_RUN) converts only rows with ts < UNTIL:
    # set it to when the wokkud logs unit started, so lines both it and Vector
    # captured during the overlap are not stored twice.
    desc "Convert Log rows into log blocks: UNTIL=<iso8601> wokku:logs:convert_rows[app_ids] (ids: comma-separated inside the brackets, or space-separated in quotes)"
    task :convert_rows, [ :app_ids ] => :environment do |_t, args|
      dry = ENV["DRY_RUN"].present?
      cutoff = begin
        ENV["UNTIL"].presence && Time.iso8601(ENV["UNTIL"])
      rescue ArgumentError
        abort "UNTIL=#{ENV['UNTIL'].inspect} is not an ISO 8601 time (e.g. 2026-12-12T03:00:00Z)"
      end
      if cutoff.nil?
        abort "UNTIL=<iso8601> is required: the time the wokkud logs unit started (rows from then on are already in blocks)" unless dry
        warn "UNTIL is not set: counting every row (a real run requires it)"
      end
      rows_for = ->(app) { cutoff ? Log.where(app_record_id: app.id).where("ts < ?", cutoff) : Log.where(app_record_id: app.id) }
      # Rake splits bracket args on commas: the rest land in args.extras.
      ids = [ args[:app_ids], *args.extras ].join(" ").split(/[\s,]+/).reject(&:blank?)
      (ids - AppRecord.where(id: ids).pluck(:id).map(&:to_s)).each { |i| warn "no such app id: #{i}" }
      apps = AppRecord.where(id: ids.presence || Log.where.not(app_record_id: nil).select(:app_record_id))
      totals = Hash.new(0)

      write_block = lambda do |app, minute, rows, procs|
        lines = rows.map do |ts, container, level, line|
          proc = procs.find { |pt| container.to_s.start_with?("wokku-#{app.name}-#{pt}.") } || "web"
          line = line.to_s.byteslice(0, 16_384).scrub("") + " …[truncated]" if line.to_s.bytesize > 16_384
          { t: ts.utc.strftime("%Y-%m-%dT%H:%M:%S.%9NZ"), p: proc, c: container, s: "stdout", l: level.to_s, m: line }.to_json
        end
        io = StringIO.new
        gz = Zlib::GzipWriter.new(io)
        gz.mtime = Time.at(0) # deterministic bytes => idempotent sha
        gz.write(lines.join("\n") + "\n")
        gz.close
        bytes = io.string
        status, = Logs::Store.ingest!(
          server: app.server, app_name: app.name, started_at: rows.first[0].utc, ended_at: rows.last[0].utc,
          line_count: rows.size, error_count: rows.count { |r| %w[error fatal].include?(r[2]) },
          sha256: Digest::SHA256.hexdigest(bytes), io: StringIO.new(bytes)
        )
        totals[status] += 1
      end

      apps.find_each do |app|
        procs = app.dyno_allocations.pluck(:process_type)
        count = rows_for.(app).count
        if dry
          minutes = rows_for.(app).distinct.count("date_trunc('minute', ts)")
          puts "#{app.name}: #{count} rows -> #{minutes} blocks (dry run)"
          totals[:rows] += count
          totals[:blocks] += minutes
          next
        end
        current = nil
        buf = []
        # Stream ordered by ts with keyset paging (find_each can't order by ts).
        last = nil
        loop do
          scope = rows_for.(app).reorder(:ts, :id)
          scope = scope.where("(ts, id) > (?, ?)", last.ts, last.id) if last
          batch = scope.limit(5000).to_a
          break if batch.empty?
          batch.each do |r|
            minute = r.ts.utc.strftime("%Y%m%d%H%M")
            if current && minute != current
              write_block.call(app, current, buf, procs)
              buf = []
            end
            current = minute
            buf << [ r.ts, r.container, r.level, r.line ]
          end
          last = batch.last
        end
        write_block.call(app, current, buf, procs) if buf.any?
        puts "#{app.name}: #{count} rows converted"
      end
      puts "done: #{totals.map { |k, v| "#{k}=#{v}" }.join(' ')} until=#{cutoff ? cutoff.utc.iso8601 : 'none'}#{' (dry run)' if dry}"
    end
  end
end
