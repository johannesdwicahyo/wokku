# Alert copy shared by the channels, push and the mailer. `ctx` is the string-keyed
# hash Traffic::Notifier builds (numbers pre-formatted, links absolute or absent).
module Traffic
  module Message
    EVENTS = %w[app_errors_high app_slow app_traffic_recovered].freeze

    def self.body(event, ctx)
      app = ctx["app_name"]
      base =
        case event
        when "app_errors_high"
          "#{ctx['errors_pct']} of requests to #{app} failed (5xx) in the last 10 minutes, #{ctx['errors_count']} errors."
        when "app_slow"
          "#{app} got slower: p95 #{ctx['p95']}#{ctx['baseline'] ? ", usually #{ctx['baseline']}" : ''}."
        else
          recovered(ctx)
        end
      base += " Since deploy v#{ctx['deploy_version']}." if ctx["deploy_version"]
      base += " Deploy: #{ctx['deploy_url']}" if ctx["deploy_version"] && ctx["deploy_url"]
      issues = Array(ctx["issues"])
      base += " Recent errors: #{issues.map { |i| [ i['title'], i['url'] ].compact.join(' ') }.join('; ')}." if issues.any?
      base += " Monitor: #{ctx['monitor_url']}" if ctx["monitor_url"]
      base
    end

    STILL_OPEN = { "errors_high" => "high error rate", "slow" => "slow responses" }.freeze

    # Names the alert that recovered; never says "normal" while another one is open.
    def self.recovered(ctx)
      app = ctx["app_name"]
      text =
        case ctx["kind"]
        when "errors_high" then "Errors on #{app} are back down#{": 5xx #{ctx['errors_pct']} of requests" if ctx['errors_pct']}."
        when "slow" then "#{app} is fast again#{": p95 #{ctx['p95']}" if ctx['p95']}."
        else "#{app} traffic alert recovered."
        end
      still = Array(ctx["still_open"]).map { |k| STILL_OPEN.fetch(k, k) }
      still.any? ? "#{text} Still open: #{still.join(', ')}." : text
    end
  end
end
