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

  it "does not copy into an existing named volume nor remove it" do
    allow(Apps::Volumes).to receive(:exists?).and_return(true)
    expect(described_class.call(app, "r:1")).to eq([ "/prometheus" ])
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(Apps::Volumes).not_to have_received(:remove!)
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
end
