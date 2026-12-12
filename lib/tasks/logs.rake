require "stringio"
require "zlib"

namespace :wokku do
  namespace :logs do
    # One-off: convert per-line `logs` rows into gzip NDJSON blocks (one per UTC
    # minute) via Logs::Store.ingest!, so history is continuous at cutover.
    # Idempotent (same bytes => same sha => :duplicate). DRY_RUN=1 writes nothing.
    desc "Convert Log rows into log blocks: wokku:logs:convert_rows[app_ids] (ids: comma-separated inside the brackets, or space-separated in quotes)"
    task :convert_rows, [ :app_ids ] => :environment do |_t, args|
      dry = ENV["DRY_RUN"].present?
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
        count = Log.where(app_record_id: app.id).count
        if dry
          minutes = Log.where(app_record_id: app.id).distinct.count("date_trunc('minute', ts)")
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
          scope = Log.where(app_record_id: app.id).reorder(:ts, :id)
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
      puts "done: #{totals.map { |k, v| "#{k}=#{v}" }.join(' ')}#{' (dry run)' if dry}"
    end
  end
end
