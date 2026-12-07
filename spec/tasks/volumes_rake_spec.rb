require "rails_helper"
require "rake"

RSpec.describe "wokku:volumes:adopt" do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("wokku:volumes:adopt")
  end

  let!(:app) { create(:app_record, name: "prom01", status: :running) }
  let(:to) { "wokku-prom01-data" }
  let(:ref) { "reg/wokku/prom01:abc" }

  before do
    create(:deploy, app_record: app, status: :succeeded, builder: "wokkud")
    allow_any_instance_of(Deploy).to receive(:wokkud_image_ref).and_return(ref)
    allow(Apps::Volumes).to receive(:image_config).and_return({ volumes: [ "/data" ], workdir: "/app" })
    allow(Apps::Volumes).to receive(:running_image).and_return(nil)
    allow(Apps::Volumes).to receive(:anonymous_source).and_return("a" * 64)
    allow(Apps::Volumes).to receive(:newest_task_volume).and_return(nil)
    allow(Apps::Volumes).to receive(:exists?).and_return(false)
    allow(Apps::Volumes).to receive(:exists?).with(anything, "a" * 64).and_return(true)
    allow(Apps::Volumes).to receive(:copy!).and_return({ files: 3, bytes: 99 })
    allow(Apps::Volumes).to receive(:remove!)
    allow(Lifecycle::Ops).to receive(:converge!)
    allow_any_instance_of(AppRecord).to receive(:wokkud_lifecycle?).and_return(true)
  end

  after { ENV.delete("DRY_RUN"); ENV.delete("FORCE") }

  def run(names = "prom01")
    task = Rake::Task["wokku:volumes:adopt"]
    task.reenable
    out = StringIO.new
    $stdout = out
    task.invoke(names)
    out.string
  ensure
    $stdout = STDOUT
  end

  it "dry run prints the plan and changes nothing" do
    ENV["DRY_RUN"] = "1"
    out = run
    expect(out).to include("/data")
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(Lifecycle::Ops).not_to have_received(:converge!)
    expect(app.reload.storage_mounts).to be_blank
  end

  it "copies, records the folder and restarts a running app" do
    out = run
    expect(Apps::Volumes).to have_received(:copy!).with(app.server, from: "a" * 64, to: to)
    expect(app.reload.storage_mounts).to eq([ "/data" ])
    expect(app.volumes_checked_image).to eq(ref)
    expect(out).to match(/prom01 \/data .*3 files 99 bytes/)
    expect(Lifecycle::Ops).to have_received(:converge!).twice
    expect(Lifecycle::Ops).to have_received(:converge!).with(app, formation: { "web" => 1 }, allow_empty: true, detect_volumes: false)
  end

  it "plans and inspects the running task's image when the recorded tag is gone, but records the ref" do
    allow(Apps::Volumes).to receive(:running_image).and_return("sha256:ec64cde74e95")
    run
    expect(Apps::Volumes).to have_received(:image_config).with(app.server, "sha256:ec64cde74e95")
    expect(app.reload.volumes_checked_image).to eq(ref)
  end

  it "stores the image id when there is no resolved ref, and skips when there is no image at all" do
    allow(Lifecycle::Ops).to receive(:current_image_ref).and_return(nil)
    allow(Apps::Volumes).to receive(:running_image).and_return("sha256:ec64cde74e95")
    run
    expect(app.reload.volumes_checked_image).to eq("sha256:ec64cde74e95")
    allow(Apps::Volumes).to receive(:running_image).and_return(nil)
    expect(run).to include("no current image")
  end

  it "uses the resolved ref for a stopped app" do
    app.update!(status: :stopped)
    allow(Apps::Volumes).to receive(:running_image).and_return("sha256:ec64cde74e95")
    run
    expect(Apps::Volumes).to have_received(:image_config).with(app.server, ref)
    expect(Apps::Volumes).not_to have_received(:running_image)
  end

  it "leaves a stopped app stopped" do
    app.update!(status: :stopped)
    run
    expect(app.reload.storage_mounts).to eq([ "/data" ])
    expect(Lifecycle::Ops).not_to have_received(:converge!)
  end

  it "adds a path with no source without copying" do
    allow(Apps::Volumes).to receive(:anonymous_source).and_return(nil)
    out = run
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(app.reload.storage_mounts).to eq([ "/data" ])
    expect(out).to include("no source")
  end

  it "skips a path whose destination exists" do
    allow(Apps::Volumes).to receive(:exists?).with(app.server, to).and_return(true)
    out = run
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(app.reload.storage_mounts).to be_blank
    expect(out).to include("destination exists")
  end

  it "on copy failure cleans up, saves nothing, does not converge after the stop and leaves the app stopped" do
    allow(Apps::Volumes).to receive(:copy!).and_raise(Apps::Volumes::CopyMismatch, "bytes 1 -> 0")
    out = run
    expect(Apps::Volumes).to have_received(:remove!).with(app.server, to)
    expect(app.reload.storage_mounts).to be_blank
    expect(app.volumes_checked_image).to be_nil
    expect(Lifecycle::Ops).to have_received(:converge!).once # the stop only
    expect(out).to include("RECOVER prom01 /data source=#{'a' * 64}")
    expect(out).to include("prom01 FAILED (left stopped): bytes 1 -> 0")
    expect(out).not_to include("restarted")
  end

  it "treats an add_storage_folder! raise like a copy failure" do
    allow_any_instance_of(AppRecord).to receive(:add_storage_folder!).and_raise("boom")
    out = run
    expect(Apps::Volumes).to have_received(:remove!).with(app.server, to)
    expect(app.reload.storage_mounts).to be_blank
    expect(Lifecycle::Ops).to have_received(:converge!).once
    expect(out).to include("RECOVER prom01 /data source=#{'a' * 64}")
    expect(out).to include("FAILED (left stopped): boom")
  end

  it "fails when the source disappeared before the copy" do
    allow(Apps::Volumes).to receive(:exists?).with(app.server, "a" * 64).and_return(false)
    out = run
    expect(Apps::Volumes).not_to have_received(:copy!)
    expect(app.reload.storage_mounts).to be_blank
    expect(Lifecycle::Ops).to have_received(:converge!).once
    expect(out).to include("source volume #{'a' * 64} disappeared")
  end

  %i[sleeping crashed].each do |st|
    it "skips a #{st} app" do
      app.update_column(:status, AppRecord.statuses[st])
      out = run
      expect(out).to include("prom01: skipped")
      expect(Apps::Volumes).not_to have_received(:copy!)
      expect(Lifecycle::Ops).not_to have_received(:converge!)
    end
  end

  it "dry run reads the image without pulling and reports a missing image" do
    ENV["DRY_RUN"] = "1"
    run
    expect(Apps::Volumes).to have_received(:image_config).with(app.server, ref, pull: false)
    allow(Apps::Volumes).to receive(:image_config).and_raise(Hosts::Ssh::CommandError, "no such image")
    expect(run).to include("prom01 image not on host — dry run can't plan it")
  end

  it "refuses ghost-87dk without FORCE and carries on" do
    create(:app_record, name: "ghost-87dk", server: app.server, team: app.team)
    out = run("ghost-87dk prom01")
    expect(out).to include("ghost-87dk: refused")
    expect(app.reload.storage_mounts).to eq([ "/data" ])
  end

  it "allows ghost-87dk with FORCE=1" do
    ghost = create(:app_record, name: "ghost-87dk", server: app.server, team: app.team, status: :stopped)
    create(:deploy, app_record: ghost, status: :succeeded, builder: "wokkud")
    ENV["FORCE"] = "1"
    run("ghost-87dk")
    expect(ghost.reload.storage_mounts).to eq([ "/data" ])
  end
end
