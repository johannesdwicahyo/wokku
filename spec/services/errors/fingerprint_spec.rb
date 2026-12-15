# frozen_string_literal: true

require "rails_helper"

RSpec.describe Errors::Fingerprint do
  def event(type: "RuntimeError", value: "boom", frames: [ { "module" => "App::Thing", "function" => "call", "in_app" => true, "lineno" => 3 } ], **extra)
    { "exception" => { "values" => [ { "type" => type, "value" => value, "stacktrace" => { "frames" => frames } } ] } }.merge(extra)
  end

  it "ignores line numbers" do
    a = event
    b = event(frames: [ { "module" => "App::Thing", "function" => "call", "in_app" => true, "lineno" => 99 } ])
    expect(described_class.for(a)).to eq(described_class.for(b))
    expect(described_class.for(a)).to match(/\A\h{64}\z/)
  end

  it "differs by function" do
    b = event(frames: [ { "module" => "App::Thing", "function" => "other", "in_app" => true } ])
    expect(described_class.for(event)).not_to eq(described_class.for(b))
  end

  it "uses the top in-app frame, falling back to the top frame" do
    frames = [ { "module" => "A", "function" => "a", "in_app" => true }, { "module" => "Lib", "function" => "z", "in_app" => false } ]
    expect(described_class.for(event(frames: frames))).to eq(described_class.for(event(frames: frames.first(1))))
    lib = [ { "module" => "Lib", "function" => "z", "in_app" => false } ]
    expect(described_class.for(event(frames: lib))).not_to eq(described_class.for(event(frames: [])))
  end

  it "lets an SDK fingerprint win unless it is the default" do
    a = event("fingerprint" => [ "custom", "x" ])
    b = event(type: "Other", "fingerprint" => [ "custom", "x" ])
    expect(described_class.for(a)).to eq(described_class.for(b))
    expect(described_class.for(event("fingerprint" => [ "{{ default }}" ]))).to eq(described_class.for(event))
  end

  it "masks ids in message-only events" do
    expect(described_class.for("message" => "user 123 not found")).to eq(described_class.for("message" => "user 456 not found"))
    expect(described_class.for("message" => "job deadbeefcafe failed")).to eq(described_class.for("message" => "job 0123456789ab failed"))
    expect(described_class.for("message" => "x 3f2504e0-4f89-11d3-9a0c-0305e82c3301")).to eq(described_class.for("message" => "x 11111111-4f89-11d3-9a0c-0305e82c3301"))
    expect(described_class.for("message" => "a")).not_to eq(described_class.for("message" => "b"))
  end

  it "builds title and culprit, truncated to 500" do
    expect(described_class.title(event)).to eq("RuntimeError: boom")
    expect(described_class.title(event(value: "x" * 900)).length).to eq(500)
    expect(described_class.title("message" => "hello")).to eq("hello")
    expect(described_class.culprit(event)).to eq("App::Thing in call")
    expect(described_class.culprit("message" => "hello")).to be_nil
  end
end
