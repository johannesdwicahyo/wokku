module Apps
  # Turns wokkud's per-hostname Caddy status-class counts and latency
  # histogram (heartbeat vitals["host_traffic"], cumulative since Caddy
  # started) into per-app deltas in RequestAggregate 5-minute buckets.
  # Never touches req_count (VisitTracker owns it).
  class TrafficTracker
    CLASSES = %w[2xx 3xx 4xx 5xx].freeze
    SLOTS = RequestAggregate::BOUNDS_MS.size + 1
    GAP_AFTER = 10.minutes

    def self.call(server, host_traffic, bounds, now: Time.current)
      return unless host_traffic.is_a?(Hash) && host_traffic.any?

      unless bounds.is_a?(Array) && bounds.map { |s| (s.to_f * 1000).round } == RequestAggregate::BOUNDS_MS
        Rails.logger.warn("traffic: histogram bounds mismatch on #{server.id}, skipping")
        return
      end

      server.app_records.includes(:domains).find_each do |app|
        next if app.domains.empty?

        process(app, host_traffic, now)
      end
    end

    def self.process(app, host_traffic, now)
      hosts = app.domains.map(&:hostname).sort
      cur = sum_hosts(host_traffic.slice(*hosts))
      cur["hosts"] = hosts
      seen = app.traffic_seen
      seen_at = app.traffic_seen_at
      app.update_columns(traffic_seen: cur, traffic_seen_at: now)
      # First observation or host set changed: baseline only.
      return if seen.blank? || seen["hosts"] != hosts

      delta = cur["count"] < seen["count"] ? cur : subtract(cur, seen)
      return if delta["count"].zero?

      write(app, delta, now, gap: seen_at.nil? || seen_at < now - GAP_AFTER)
    end

    def self.sum_hosts(entries)
      acc = { "classes" => Hash.new(0), "buckets" => Array.new(SLOTS, 0), "sum" => 0.0, "count" => 0 }
      entries.each_value do |e|
        next unless e.is_a?(Hash) && e["buckets"].is_a?(Array) && e["buckets"].size == SLOTS

        CLASSES.each { |c| acc["classes"][c] += e.dig("classes", c).to_i }
        e["buckets"].each_with_index { |n, i| acc["buckets"][i] += n.to_i }
        acc["sum"] += e["sum"].to_f
        acc["count"] += e["count"].to_i
      end
      acc["classes"] = acc["classes"].to_h
      acc
    end

    def self.subtract(cur, seen)
      {
        "classes" => CLASSES.to_h { |c| [ c, [ cur["classes"][c].to_i - seen["classes"][c].to_i, 0 ].max ] },
        "buckets" => cur["buckets"].zip(seen["buckets"]).map { |a, b| [ a - b.to_i, 0 ].max },
        "sum" => [ cur["sum"] - seen["sum"].to_f, 0.0 ].max,
        "count" => cur["count"] - seen["count"]
      }
    end

    def self.write(app, delta, now, gap:)
      start = RequestAggregate.bucket_for(now)
      probes = VisitTracker.take_probe_classes(app)
      # Cumulative -> per-bucket counts.
      cum = delta["buckets"]
      per = cum.each_with_index.map { |n, i| [ n - (i.zero? ? 0 : cum[i - 1]), 0 ].max }
      # Maintenance (static 503) and stopped (502) errors are the customer's choice, not an outage.
      asleep = app.sleeping? || app.stopped? || app.maintenance_mode? ||
        (app.woke_at.present? && app.woke_at >= start - RequestAggregate::BUCKET_SECONDS)
      c = CLASSES.to_h { |k| [ k, [ delta["classes"][k] - probes[k], 0 ].max ] }

      # Race-safe: one atomic upsert; arrays are added element-wise in SQL.
      row = RequestAggregate.connection.select_one(RequestAggregate.sanitize_sql([ <<~SQL, { id: app.id, start: start, c2: c["2xx"], c3: c["3xx"], c4: c["4xx"], c5: c["5xx"], buckets: "{#{per.join(',')}}", sum: delta["sum"], asleep: asleep, gap: gap } ]))
        INSERT INTO request_aggregates (app_record_id, bucket_start, count_2xx, count_3xx, error_4xx, error_5xx, duration_buckets, duration_sum, asleep_or_waking, gap, created_at)
        VALUES (:id, :start, :c2, :c3, :c4, :c5, CAST(:buckets AS integer[]), :sum, :asleep, :gap, now())
        ON CONFLICT (app_record_id, bucket_start) DO UPDATE SET
          count_2xx = request_aggregates.count_2xx + EXCLUDED.count_2xx,
          count_3xx = request_aggregates.count_3xx + EXCLUDED.count_3xx,
          error_4xx = request_aggregates.error_4xx + EXCLUDED.error_4xx,
          error_5xx = request_aggregates.error_5xx + EXCLUDED.error_5xx,
          duration_buckets = ARRAY(SELECT COALESCE(a, 0) + COALESCE(b, 0)
            FROM unnest(request_aggregates.duration_buckets, EXCLUDED.duration_buckets) AS t(a, b)),
          duration_sum = COALESCE(request_aggregates.duration_sum, 0) + EXCLUDED.duration_sum,
          asleep_or_waking = COALESCE(request_aggregates.asleep_or_waking, false) OR EXCLUDED.asleep_or_waking,
          gap = COALESCE(request_aggregates.gap, false) OR EXCLUDED.gap
        RETURNING id, duration_buckets
      SQL
      buckets = RequestAggregate.find(row["id"]).duration_buckets
      RequestAggregate.where(id: row["id"]).update_all(
        p50_ms: RequestAggregate.percentile_ms(buckets, 0.5), p95_ms: RequestAggregate.percentile_ms(buckets, 0.95)
      )
    end
  end
end
