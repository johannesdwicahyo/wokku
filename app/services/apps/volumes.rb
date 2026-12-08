require "shellwords"

module Apps
  # The one place that runs docker volume commands on an app's host over SSH.
  class Volumes
    class CopyMismatch < StandardError; end
    class InUse < StandardError; end
    class Claimed < StandardError; end

    # wokkud-owned host volumes (wokkud/internal/builder/rootless.go,
    # scanner/scanner.go). No app may name one (AppRecord validation): an app
    # "buildkit" with /cache would otherwise create it first on a fresh or
    # pruned host and wokkud would mount the customer's volume as shared infra.
    INFRA = %w[wokku-buildkit-cache wokku-trivy-cache].freeze

    NAME_RE = /\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,254}\z/
    ANON_RE = /\A\h{64}\z/
    MOUNTS_FMT = %({{range .Mounts}}{{.Type}} {{.Name}} {{.Destination}}{{"\\n"}}{{end}})
    # Measured inside the throwaway container: the SSH user may not read /var/lib/docker/volumes.
    # busybox has no `du -b`, so sum `stat -c %s`.
    MEASURE = 'for d in from to; do ' \
              'echo "$d $(find /$d -type f | wc -l) $(find /$d -type f -exec stat -c %s {} + | awk \'{s+=$1} END{print s+0}\')"; ' \
              "done"

    class << self
      # pull: false is for request paths (30 s proxy cap): one short inspect, no pull.
      def image_config(server, image_ref, pull: true)
        ref = Shellwords.escape(image_ref)
        cmd = "docker image inspect -f #{Shellwords.escape("{{json .Config.Volumes}}|{{.Config.WorkingDir}}")} -- #{ref}"
        out = begin
          ssh(server).run_raw(cmd, timeout: pull ? 30 : 8)
        rescue Hosts::Ssh::CommandError
          raise unless pull
          ssh(server).run_raw("docker pull -q -- #{ref}", timeout: 600)
          ssh(server).run_raw(cmd, timeout: 30)
        end
        json, workdir = out.strip.split("|", 2)
        { volumes: (JSON.parse(json.to_s) || {}).keys, workdir: workdir.presence }
      end

      def anonymous_source(server, app_name, path)
        find_volume(server, app_name, path, all: false)
      end

      def newest_task_volume(server, app_name, path)
        find_volume(server, app_name, path, all: true)
      end

      # Image id (sha256:…) of the newest RUNNING web task, nil when none runs.
      # The recorded tag may have been pruned from the host while the task keeps
      # running its image, so this is the inspectable source of truth.
      def running_image(server, app_name)
        name = newest_task(server, app_name, all: false)
        return nil unless name
        ssh(server).run_raw("docker inspect -f #{Shellwords.escape('{{.Image}}')} #{Shellwords.escape(name)}", timeout: 30).strip.presence
      end

      def copy!(server, from:, to:)
        [ from, to ].each { |n| check_name!(n) }
        f, t = Shellwords.escape(from), Shellwords.escape(to)
        s = ssh(server)
        s.run_raw("docker volume create #{t}", timeout: 30)
        s.run_raw("docker run --rm --network none -v #{f}:/from:ro -v #{t}:/to alpine:3.20 sh -c " \
                  "#{Shellwords.escape("cp -a /from/. /to/ && #{MEASURE}")}", timeout: 3600)
          .then { |out| verify!(out) }
      end

      def exists?(server, name, timeout: 30)
        check_name!(name)
        ssh(server).run_raw("docker volume ls -q -f name=^#{Shellwords.escape(name)}$", timeout: timeout)
          .split("\n").map(&:strip).include?(name)
      end

      # For writers that set storage_mounts directly (template deploy, clone):
      # call before saving the folders, so a refused app never records (and on
      # delete never removes) the foreign volume. Volumes are keyed by app name
      # and names are reused, so one already on the host is a leftover of a
      # deleted app or an infra volume (wokku-buildkit-cache) — Swarm would
      # mount it as-is. Fails closed when the host can't answer.
      def ensure_unclaimed!(app)
        app.all_volume_names.each do |name|
          taken = begin
            exists?(app.server, name, timeout: 8)
          rescue StandardError => e
            raise Claimed, "couldn't verify volume #{name} on the host (#{e.message}); refusing to mount it"
          end
          raise Claimed, "volume #{name} already exists on the host (a leftover or infra volume); refusing to mount it" if taken
        end
      end

      # Every wokku-* volume on the host (the filter is a regex; start_with? makes it exact).
      def wokku_volumes(server)
        ssh(server).run_raw("docker volume ls -q --filter 'name=^wokku-'", timeout: 30)
          .split("\n").map(&:strip).select { |n| n.start_with?("wokku-") }
      end

      # stack.remove returns before Swarm reaps the task containers, and
      # `docker volume rm` refuses while any container (even exited) holds the
      # volume — wait them out, or raise so the caller reports the leftover.
      def remove!(server, name)
        check_name!(name)
        return unless exists?(server, name)
        s = ssh(server)
        n = Shellwords.escape(name)
        waited = 0
        until s.run_raw("docker ps -aq --filter volume=#{n}", timeout: 30).strip.empty?
          raise InUse, "volume #{name} still in use after #{in_use_wait}s" if waited >= in_use_wait
          sleep in_use_poll_interval
          waited += in_use_poll_interval
        end
        s.run_raw("docker volume rm #{n}", timeout: 60)
      end

      def in_use_poll_interval = 3
      def in_use_wait = 60

      private

      def ssh(server) = Hosts::Ssh.new(server)

      def check_name!(name)
        raise ArgumentError, "invalid volume name: #{name.inspect}" unless name.to_s.match?(NAME_RE)
      end

      def verify!(out)
        m = out.lines.map(&:split).to_h { |d, files, bytes| [ d, [ files.to_i, bytes.to_i ] ] }
        (sf, sb), (df, db) = m.fetch("from"), m.fetch("to")
        # Exact: every caller copies from a stopped source.
        raise CopyMismatch, "file count #{sf} -> #{df}" if sf != df
        raise CopyMismatch, "bytes #{sb} -> #{db}" if sb != db
        { files: df, bytes: db }
      end

      def newest_task(server, app_name, all:)
        s = ssh(server)
        prefix = "wokku-#{app_name}-web."
        ps = "docker ps#{' -a' if all} --filter #{Shellwords.escape("name=^#{prefix}")} " \
             "--format #{Shellwords.escape("{{.CreatedAt}}\t{{.Names}}")}"
        rows = s.run_raw(ps, timeout: 30).lines.map { |l| l.chomp.split("\t", 2) }
                .select { |_, n| n.to_s.start_with?(prefix) }
        rows.max_by(&:first)&.last
      end

      def find_volume(server, app_name, path, all:)
        name = newest_task(server, app_name, all: all)
        return nil unless name
        s = ssh(server)
        s.run_raw("docker inspect -f #{Shellwords.escape(MOUNTS_FMT)} #{Shellwords.escape(name)}", timeout: 30)
          .lines.map { |l| l.chomp.split(" ", 3) }
          .find { |type, vol, dest| type == "volume" && dest == path && vol.to_s.match?(ANON_RE) }&.at(1)
      end
    end
  end
end
