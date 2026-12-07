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

    it "uses a short inspect timeout" do
      expect(ssh).to receive(:run_raw).with(/docker image inspect/, timeout: 8).and_return("null|")
      described_class.image_config(server, "x:1", pull: false)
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

    it "creates, copies, measures and returns counts" do
      cmds = stub_copy("10 1000", "10 1005")
      expect(described_class.copy!(server, from: anon, to: "wokku-app-data")).to eq(files: 10, bytes: 1005)
      expect(cmds[0]).to eq("docker volume create wokku-app-data")
      expect(cmds[1]).to match(/docker run --rm -v #{anon}:\/from:ro -v wokku-app-data:\/to alpine:3.20 sh -c/)
    end

    it "raises on file count mismatch" do
      stub_copy("10 100", "9 100")
      expect { described_class.copy!(server, from: anon, to: "wokku-app-data") }.to raise_error(described_class::CopyMismatch)
    end

    it "raises on byte drift over 1% and when empty source gets bytes" do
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

    it "removes only when present" do
      allow(ssh).to receive(:run_raw).with(/volume ls/, timeout: 30).and_return("wokku-a-d\n")
      expect(ssh).to receive(:run_raw).with("docker volume rm wokku-a-d", timeout: 60)
      described_class.remove!(server, "wokku-a-d")
    end

    it "is a no-op when absent" do
      allow(ssh).to receive(:run_raw).with(/volume ls/, timeout: 30).and_return("")
      expect(ssh).not_to receive(:run_raw).with(/volume rm/, anything)
      described_class.remove!(server, "wokku-a-d")
    end
  end
end
