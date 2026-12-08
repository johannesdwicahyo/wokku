require "rails_helper"

RSpec.describe Apps::Volumes do
  let(:server) { build_stubbed(:server) }
  let(:ssh) { instance_double(Hosts::Ssh) }
  let(:anon) { "a" * 64 }

  before { allow(Hosts::Ssh).to receive(:new).with(server).and_return(ssh) }

  describe ".image_config" do
    it "parses volumes and workdir" do
      allow(ssh).to receive(:run_raw).and_return(%({"/var/lib/ghost/content":{}}|/var/lib/ghost\n))
      expect(described_class.image_config(server, "ghost:5")).to eq(volumes: [ "/var/lib/ghost/content" ], workdir: "/var/lib/ghost")
    end

    it "handles null volumes and empty workdir" do
      allow(ssh).to receive(:run_raw).and_return("null|\n")
      expect(described_class.image_config(server, "x")).to eq(volumes: [], workdir: nil)
    end

    it "pulls once when inspect fails, then retries" do
      calls = []
      allow(ssh).to receive(:run_raw) do |cmd, **|
        calls << cmd
        raise Hosts::Ssh::CommandError.new("no", exit_code: 1, stderr: "") if calls.size == 1
        "null|"
      end
      described_class.image_config(server, "x:1")
      expect(calls.map { |c| c[/docker (\w+ \w+|\w+)/] }).to eq([ "docker image inspect", "docker pull", "docker image inspect" ])
    end

    it "raises when the retry also fails" do
      allow(ssh).to receive(:run_raw).and_raise(Hosts::Ssh::CommandError.new("no", exit_code: 1, stderr: ""))
      expect { described_class.image_config(server, "x") }.to raise_error(Hosts::Ssh::CommandError)
    end
  end

  describe ".image_config pull: false" do
    it "never pulls and raises the inspect error" do
      calls = []
      allow(ssh).to receive(:run_raw) do |cmd, **|
        calls << cmd
        raise Hosts::Ssh::CommandError.new("no", exit_code: 1, stderr: "")
      end
      expect { described_class.image_config(server, "x:1", pull: false) }.to raise_error(Hosts::Ssh::CommandError)
      expect(calls.size).to eq(1)
      expect(calls.join).not_to include("docker pull")
    end

    it "ends options before the image ref in inspect and pull" do
      calls = []
      allow(ssh).to receive(:run_raw) do |cmd, **|
        calls << cmd
        raise Hosts::Ssh::CommandError.new("no", exit_code: 1, stderr: "") if calls.size == 1
        "null|"
      end
      described_class.image_config(server, "-x:1")
      expect(calls).to all(end_with(" -- -x:1"))
    end

    it "uses a short inspect timeout" do
      expect(ssh).to receive(:run_raw).with(/docker image inspect/, timeout: 8).and_return("null|")
      described_class.image_config(server, "x:1", pull: false)
    end
  end

  describe ".running_image" do
    it "returns the image id of the newest running web task" do
      expect(ssh).to receive(:run_raw).with(/docker ps --filter/, timeout: 30)
        .and_return("2026-01-01\twokku-app-web.1.old\n2026-02-01\twokku-app-web.1.new\n")
      expect(ssh).to receive(:run_raw).with(/docker inspect -f .*\.Image.* wokku-app-web\.1\.new\z/, timeout: 30)
        .and_return("sha256:ec64cde74e95\n")
      expect(described_class.running_image(server, "app")).to eq("sha256:ec64cde74e95")
    end

    it "returns nil when no task is running" do
      allow(ssh).to receive(:run_raw).with(/docker ps /, timeout: 30).and_return("")
      expect(described_class.running_image(server, "app")).to be_nil
    end
  end

  describe "volume lookup" do
    let(:mounts) { "volume wokku-app-data /data\nvolume #{anon} /data\nvolume #{anon.tr('a', 'b')} /other\nbind  /data\n" }

    it "returns the anonymous volume at path, ignoring named ones" do
      allow(ssh).to receive(:run_raw).with(/docker ps /, timeout: 30).and_return("2026-01-01\twokku-app-web.1.abc\n")
      allow(ssh).to receive(:run_raw).with(/docker inspect/, timeout: 30).and_return(mounts)
      expect(described_class.anonymous_source(server, "app", "/data")).to eq(anon)
      expect(described_class.anonymous_source(server, "app", "/nope")).to be_nil
    end

    it "returns nil when there is no task" do
      allow(ssh).to receive(:run_raw).with(/docker ps /, timeout: 30).and_return("")
      expect(described_class.anonymous_source(server, "app", "/data")).to be_nil
    end

    it "picks the newest task including exited" do
      expect(ssh).to receive(:run_raw).with(/docker ps -a /, timeout: 30)
        .and_return("2026-01-01\twokku-app-web.1.old\n2026-02-01\twokku-app-web.1.new\n")
      expect(ssh).to receive(:run_raw).with(/docker inspect.* wokku-app-web\.1\.new\z/, timeout: 30).and_return(mounts)
      expect(described_class.newest_task_volume(server, "app", "/data")).to eq(anon)
    end
  end

  describe ".copy!" do
    def stub_copy(from_counts, to_counts)
      cmds = []
      allow(ssh).to receive(:run_raw) do |cmd, **|
        cmds << cmd
        cmd.include?("docker run") ? "from #{from_counts}\nto #{to_counts}\n" : ""
      end
      cmds
    end

    it "creates, copies with no network, measures and returns counts" do
      cmds = stub_copy("10 1000", "10 1000")
      expect(described_class.copy!(server, from: anon, to: "wokku-app-data")).to eq(files: 10, bytes: 1000)
      expect(cmds[0]).to eq("docker volume create wokku-app-data")
      expect(cmds[1]).to match(/docker run --rm --network none -v #{anon}:\/from:ro -v wokku-app-data:\/to alpine:3.20 sh -c/)
    end

    it "requires exact byte equality (every source is stopped)" do
      stub_copy("10 1000", "10 1005")
      expect { described_class.copy!(server, from: anon, to: "wokku-app-data") }.to raise_error(described_class::CopyMismatch, /bytes/)
    end

    it "raises on file count mismatch" do
      stub_copy("10 100", "9 100")
      expect { described_class.copy!(server, from: anon, to: "wokku-app-data") }.to raise_error(described_class::CopyMismatch)
    end

    it "raises on byte drift and when empty source gets bytes" do
      stub_copy("10 1000", "10 1100")
      expect { described_class.copy!(server, from: anon, to: "wokku-app-data") }.to raise_error(described_class::CopyMismatch)
      stub_copy("0 0", "0 5")
      expect { described_class.copy!(server, from: anon, to: "wokku-app-data") }.to raise_error(described_class::CopyMismatch)
    end
  end

  describe "exists? / remove!" do
    it "rejects unsafe names" do
      expect { described_class.remove!(server, "x; rm -rf /") }.to raise_error(ArgumentError)
      expect { described_class.exists?(server, "") }.to raise_error(ArgumentError)
    end

    it "removes only when present and no container references it" do
      allow(ssh).to receive(:run_raw).with(/volume ls/, timeout: 30).and_return("wokku-a-d\n")
      allow(ssh).to receive(:run_raw).with("docker ps -aq --filter volume=wokku-a-d", timeout: 30).and_return("")
      expect(ssh).to receive(:run_raw).with("docker volume rm wokku-a-d", timeout: 60)
      described_class.remove!(server, "wokku-a-d")
    end

    it "waits for task containers to go before removing (I2a)" do
      allow(described_class).to receive(:in_use_poll_interval).and_return(0.01)
      allow(described_class).to receive(:sleep)
      allow(ssh).to receive(:run_raw).with(/volume ls/, timeout: 30).and_return("wokku-a-d\n")
      allow(ssh).to receive(:run_raw).with(/docker ps -aq --filter volume=wokku-a-d/, timeout: 30)
        .and_return("abc123\n", "abc123\n", "")
      expect(ssh).to receive(:run_raw).with("docker volume rm wokku-a-d", timeout: 60).ordered
      described_class.remove!(server, "wokku-a-d")
      expect(described_class).to have_received(:sleep).twice
    end

    it "raises InUse (and never rms) when containers outlive the cap" do
      allow(described_class).to receive(:in_use_poll_interval).and_return(1)
      allow(described_class).to receive(:in_use_wait).and_return(3)
      allow(described_class).to receive(:sleep)
      allow(ssh).to receive(:run_raw).with(/volume ls/, timeout: 30).and_return("wokku-a-d\n")
      allow(ssh).to receive(:run_raw).with(/docker ps -aq/, timeout: 30).and_return("abc123\n")
      expect(ssh).not_to receive(:run_raw).with(/volume rm/, anything)
      expect { described_class.remove!(server, "wokku-a-d") }.to raise_error(described_class::InUse, /wokku-a-d/)
      expect(described_class).to have_received(:sleep).exactly(3).times
    end

    it "takes a short timeout for exists?" do
      expect(ssh).to receive(:run_raw).with(/volume ls/, timeout: 8).and_return("")
      expect(described_class.exists?(server, "wokku-a-d", timeout: 8)).to be false
    end

    it "is a no-op when absent" do
      allow(ssh).to receive(:run_raw).with(/volume ls/, timeout: 30).and_return("")
      expect(ssh).not_to receive(:run_raw).with(/volume rm/, anything)
      described_class.remove!(server, "wokku-a-d")
    end
  end

  describe ".ensure_unclaimed!" do
    let(:app) { build_stubbed(:app_record, name: "x", server: server, storage_mounts: [ "/data" ], storage_mounts_ignored: [ "/cache" ]) }

    it "passes when none of the app's volumes exist" do
      expect(ssh).to receive(:run_raw).with(/volume ls/, timeout: 8).twice.and_return("")
      expect { described_class.ensure_unclaimed!(app) }.not_to raise_error
    end

    it "raises Claimed naming the volume when one already exists (mounts or ignored)" do
      allow(ssh).to receive(:run_raw).with(/wokku-x-data/, timeout: 8).and_return("")
      allow(ssh).to receive(:run_raw).with(/wokku-x-cache/, timeout: 8).and_return("wokku-x-cache\n")
      expect { described_class.ensure_unclaimed!(app) }
        .to raise_error(described_class::Claimed, /volume wokku-x-cache already exists on the host .*refusing to mount it/)
    end

    it "fails closed when the host check errors" do
      allow(ssh).to receive(:run_raw).and_raise(Hosts::Ssh::CommandError.new("ssh down", exit_code: 255, stderr: ""))
      expect { described_class.ensure_unclaimed!(app) }
        .to raise_error(described_class::Claimed, /couldn't verify volume wokku-x-data/)
    end
  end

  describe ".wokku_volumes" do
    it "lists only exact wokku- names" do
      expect(ssh).to receive(:run_raw).with("docker volume ls -q --filter 'name=^wokku-'", timeout: 30)
        .and_return("wokku-a-data\nmy-wokku-x\nwokku-buildkit-cache\n\n")
      expect(described_class.wokku_volumes(server)).to eq(%w[wokku-a-data wokku-buildkit-cache])
    end
  end
end
