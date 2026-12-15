# Readers for untrusted, arbitrarily-shaped error payloads. Everything returned
# is plain data; views must render it through ERB escaping (never html_safe/raw).
module ErrorIssuesHelper
  def error_hash(value) = value.is_a?(Hash) ? value : {}
  def error_list(value) = value.is_a?(Array) ? value : []

  # [{type:, value:, frames: [...innermost first]}] from a Sentry event.
  def error_exceptions(payload)
    values = error_list(error_hash(error_hash(payload)["exception"])["values"])
    values.map do |v|
      v = error_hash(v)
      frames = error_list(error_hash(v["stacktrace"])["frames"]).select { |f| f.is_a?(Hash) }
      { type: v["type"].to_s, value: v["value"].to_s, frames: frames.reverse }
    end
  end

  def error_frame_location(frame)
    [ frame["filename"] || frame["abs_path"], frame["lineno"] ].compact.join(":")
  end

  def error_pairs(value) = error_hash(value).map { |k, v| [ k.to_s, v.is_a?(String) ? v : v.to_json ] }
end
