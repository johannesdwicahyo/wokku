require "rails_helper"

RSpec.describe Apps::VolumeDetector do
  let(:app) { create(:app_record, name: "prom01") }
  let(:anon) { "ab" * 32 }
  let(:cfg) { { volumes: [ "/prometheus" ], workdir: "/app" } }

  before do
    allow(Apps::Volumes).to receive(:image_config).and_return(cfg)
    allow(Apps::Volumes).to receive(:anonymous_source).and_return(anon)
    allow(Apps::Volumes).to receive(:exists?).and_return(false)
    allow(Apps::Volumes).to receive(:copy!).and_return({ files: 1, bytes: 1 })
    allow(Apps::Volumes).to receive(:remove!)
    allow(Lifecycle::Ops).to receive(:converge!)
  end

  it "adds a detected folder, copies the anonymous volume first and records the image" do
    expect(described_class.call(app, "r:1")).to eq([ "/prometheus" ])
    expect(Apps::Volumes).to have_received(:copy!).with(app.server, from: anon, to: "wokku-prom01-prometheus")
    app.reload
    expect(app.storage_mounts).to eq([ "/prometheus" ])
    expect(app.storage_mount_sources["/prometheus"]).to eq("detected")
    expect(app.volumes_checked_image).to eq("r:1")
    expect(Activity.where(action: "app.storage.detected").count).to eq(1)
  end

  it "skips ignored paths" do
    app.update!(storage_mounts_ignored: [ "/prometheus" ])
    expect(described_class.call(app, "r:1")).to eq([])
    expect(app.reload.volumes_checked_image).to eq("r:1")
  end

  it "keeps an existing template folder as template" do
    app.update!(storage_mounts: [ "/prometheus" ], storage_mount_sources: { "/prometheus" => "template" })
    expect(described_class.call(app, "r:1")).to eq([])
    expect(app.reload.storage_mount_sources["/prometheus"]).to eq("template")
  end

  it "adds without copying when no container runs" do
    allow(Apps::Volumes).to receive(:anonymous_source).and_return(nil)
    expect(described_class.call(app, "r:1")).to eq([ "/prometheus" ])
    expect(Apps::Volumes).not_to have_received(:copy!)
  end

  it "never adopts a leftover named volume when no container runs (I2b)" do
    allow(Apps::Volumes).to receive(:anonymous_source).and_return(nil)
    allow(Apps::Volumes).to receive(:exists?).and_return(true)
    allow(Sentry).to receive(:capture_message)
    expect(described_class.call(app, "r:1")).to eq([])
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(Apps::Volumes).not_to have_received(:remove!)
    expect(app.reload.storage_mounts).to eq([])
    expect(Sentry).to have_received(:capture_message).with(/leftover volume wokku-prom01-prometheus/)
  end

  it "records every planned source volume when the copy fails (I6)" do
    allow(Apps::Volumes).to receive(:image_config).and_return(cfg.merge(volumes: [ "/prometheus", "/other" ]))
    other = "cd" * 32
    allow(Apps::Volumes).to receive(:anonymous_source).with(anything, "prom01", "/other").and_return(other)
    allow(Apps::Volumes).to receive(:copy!).and_raise(Apps::Volumes::CopyMismatch, "bytes 1 -> 2")
    allow(Sentry).to receive(:capture_exception)
    expect(described_class.call(app, "r:1")).to eq([])
    sources = { "/prometheus" => anon, "/other" => other }
    expect(Sentry).to have_received(:capture_exception)
      .with(instance_of(Apps::Volumes::CopyMismatch), extra: hash_including(sources: sources))
    act = Activity.find_by(action: "app.storage.detect_failed")
    expect(act.metadata).to include("sources" => sources, "error" => /bytes 1 -> 2/)
  end

  it "does nothing for an already-checked image" do
    app.update!(volumes_checked_image: "r:1")
    expect(described_class.call(app, "r:1")).to eq([])
    expect(Apps::Volumes).not_to have_received(:image_config)
  end

  it "returns [] and reports to Sentry when inspection fails" do
    err = Hosts::Ssh::CommandError.new("boom")
    allow(Apps::Volumes).to receive(:image_config).and_raise(err)
    allow(Sentry).to receive(:capture_exception)
    expect(described_class.call(app, "r:1")).to eq([])
    expect(app.reload.volumes_checked_image).to be_nil
    expect(Sentry).to have_received(:capture_exception).with(err, extra: hash_including(:app))
  end

  # Sentry 87: lscr.io throttles pulls during the daily template check.
  it "skips quietly when the registry rate-limits the pull, and checks again next deploy" do
    err = Hosts::Ssh::CommandError.new("Host command failed: docker pull\nerror pulling image configuration: toomanyrequests: retry-after: 108µs")
    allow(Apps::Volumes).to receive(:image_config).and_raise(err)
    allow(Sentry).to receive(:capture_exception)
    expect(described_class.call(app, "r:1")).to eq([])
    expect(app.reload.volumes_checked_image).to be_nil
    expect(Sentry).not_to have_received(:capture_exception)
  end

  it "skips the root volume" do
    allow(Apps::Volumes).to receive(:image_config).and_return(cfg.merge(volumes: [ "/" ]))
    expect(described_class.call(app, "r:1")).to eq([])
    expect(app.reload.storage_mounts).to eq([])
  end

  it "caps at the folder limit in image order" do
    allow(Apps::Volumes).to receive(:image_config).and_return(cfg.merge(volumes: (1..7).map { |i| "/d#{i}" }))
    expect(described_class.call(app, "r:1")).to eq((1..5).map { |i| "/d#{i}" })
  end

  it "removes a destination it created when the copy fails, and saves nothing" do
    allow(Apps::Volumes).to receive(:copy!).and_raise(Apps::Volumes::CopyMismatch)
    expect(described_class.call(app, "r:1")).to eq([])
    expect(Apps::Volumes).to have_received(:remove!).with(app.server, "wokku-prom01-prometheus")
    app.reload
    expect(app.storage_mounts).to eq([])
    expect(app.volumes_checked_image).to be_nil
  end

  context "with several paths and failures" do
    let(:cfg) { { volumes: [ "/a", "/b" ], workdir: "/app" } }

    it "removes every created destination when a later copy fails" do
      allow(Apps::Volumes).to receive(:copy!).with(anything, from: anon, to: "wokku-prom01-b").and_raise(Apps::Volumes::CopyMismatch)
      expect(described_class.call(app, "r:1")).to eq([])
      expect(Apps::Volumes).to have_received(:remove!).with(app.server, "wokku-prom01-a")
      expect(Apps::Volumes).to have_received(:remove!).with(app.server, "wokku-prom01-b")
      expect(app.reload.storage_mounts).to eq([])
    end

    it "keeps removing when one remove! raises, and still returns []" do
      allow(Apps::Volumes).to receive(:copy!).with(anything, from: anon, to: "wokku-prom01-b").and_raise(Apps::Volumes::CopyMismatch)
      allow(Apps::Volumes).to receive(:remove!).with(anything, "wokku-prom01-b").and_raise(Hosts::Ssh::CommandError.new("x"))
      expect(described_class.call(app, "r:1")).to eq([])
      expect(Apps::Volumes).to have_received(:remove!).with(app.server, "wokku-prom01-a")
      expect(app.reload.storage_mounts).to eq([])
    end

    it "rolls back folders and removes created volumes when saving fails" do
      allow(Activity).to receive(:log).and_raise(StandardError, "db")
      expect(described_class.call(app, "r:1")).to eq([])
      app.reload
      expect(app.storage_mounts).to eq([])
      expect(app.volumes_checked_image).to be_nil
      expect(Apps::Volumes).to have_received(:remove!).with(app.server, "wokku-prom01-a")
      expect(Apps::Volumes).to have_received(:remove!).with(app.server, "wokku-prom01-b")
    end
  end

  it "stops the app (without detection) before copying" do
    order = []
    allow(Lifecycle::Ops).to receive(:converge!) { order << :stop }
    allow(Apps::Volumes).to receive(:copy!) { order << :copy; { files: 1, bytes: 1 } }
    described_class.call(app, "r:1")
    expect(order).to eq([ :stop, :copy ])
    expect(Lifecycle::Ops).to have_received(:converge!)
      .with(app, formation: Lifecycle::Ops.stop_formation(app), allow_empty: true, detect_volumes: false)
  end

  it "does not stop the app when nothing needs copying" do
    allow(Apps::Volumes).to receive(:anonymous_source).and_return(nil)
    described_class.call(app, "r:1")
    expect(Lifecycle::Ops).not_to have_received(:converge!)
  end

  it "copies nothing and saves nothing when the stop fails" do
    allow(Lifecycle::Ops).to receive(:converge!).and_raise(Lifecycle::Ops::Timeout, "no")
    expect(described_class.call(app, "r:1")).to eq([])
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(app.reload.storage_mounts).to eq([])
    expect(app.volumes_checked_image).to be_nil
  end

  it "skips a path whose destination exists while an anonymous source exists" do
    allow(Apps::Volumes).to receive(:exists?).and_return(true)
    allow(Sentry).to receive(:capture_message)
    expect(described_class.call(app, "r:1")).to eq([])
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(Apps::Volumes).not_to have_received(:remove!)
    expect(app.reload.storage_mounts).to eq([])
  end

  it "leaves the caller's in-memory record unchanged when saving fails" do
    mounts_before = app.storage_mounts.dup
    mfc_before = app.mounts_for_converge
    allow(app).to receive(:update!).and_wrap_original do |m, attrs|
      raise "boom" if attrs.key?(:volumes_checked_image)
      m.call(attrs)
    end
    expect(described_class.call(app, "r:1")).to eq([])
    expect(app.storage_mounts).to eq(mounts_before)
    expect(app.mounts_for_converge).to eq(mfc_before)
    expect(app.volumes_checked_image).to be_nil
  end
end
