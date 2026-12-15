# frozen_string_literal: true

require "digest"

module Errors
  # Groups Sentry events: SDK fingerprint, else exception type + top in-app frame
  # (no line number), else the masked message.
  module Fingerprint
    DEFAULT = [ "{{ default }}" ].freeze
    MASKS = [ [ /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/, "<uuid>" ], [ /\h{8,}/, "<hex>" ], [ /\d+/, "<n>" ] ].freeze

    module_function

    def for(event)
      sdk = event["fingerprint"]
      parts = sdk.is_a?(Array) && sdk.any? && sdk != DEFAULT ? sdk.map(&:to_s) : default_parts(event)
      Digest::SHA256.hexdigest(parts.join("\n"))
    end

    def title(event)
      ex = exception(event)
      (ex ? [ ex["type"], ex["value"] ].compact.join(": ") : message(event)).to_s[0, 500]
    end

    def culprit(event)
      f = frame(exception(event)) or return
      where = f["module"].presence || f["filename"].presence
      [ where, f["function"].presence ].compact.join(" in ").presence&.[](0, 500)
    end

    def default_parts(event)
      ex = exception(event)
      return [ MASKS.reduce(message(event).to_s) { |s, (re, to)| s.gsub(re, to) } ] unless ex

      f = frame(ex) || {}
      [ ex["type"].to_s, (f["module"].presence || f["filename"]).to_s, f["function"].to_s ]
    end

    # Sentry lists the innermost exception last and frames oldest-first.
    # Events are untrusted: a list `exception` is the legacy shape; non-hash entries are skipped.
    def exception(event)
      ex = event["exception"]
      hashes(ex.is_a?(Hash) ? ex["values"] : ex).last
    end

    def frame(ex)
      st = ex && ex["stacktrace"]
      frames = hashes(st.is_a?(Hash) ? st["frames"] : nil)
      frames.reverse.find { |f| f["in_app"] } || frames.last
    end

    def message(event)
      le = event["logentry"].is_a?(Hash) ? event["logentry"] : {}
      m = event["message"] || le["formatted"] || le["message"]
      m.is_a?(Hash) ? (m["formatted"] || m["message"]) : m
    end

    def hashes(list) = list.is_a?(Array) ? list.grep(Hash) : []
  end
end
