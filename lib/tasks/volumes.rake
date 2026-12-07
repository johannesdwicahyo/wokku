# One-off: move apps off throwaway (anonymous) Docker volumes onto named data
# folders. Run by hand:  DRY_RUN=1 bin/rails "wokku:volumes:adopt[prom01 ghost-uoes]"
# Never touches the source volumes. FORCE=1 is required for ghost-87dk.
module VolumesAdopt
  FORCE_ONLY = %w[ghost-87dk].freeze

  module_function

  def run(names)
    names.each do |name|
      app = AppRecord.find_by(name: name)
      if app.nil?
        puts "#{name}: not found"
      elsif FORCE_ONLY.include?(name) && ENV["FORCE"] != "1"
        puts "#{name}: refused (founder decision; set FORCE=1 to include it)"
      else
        adopt(app)
      end
    rescue StandardError => e
      puts "#{name}: FAILED #{e.class}: #{e.message}"
    end
  end

  # Mirrors Apps::Lifecycle::Renamer#current_image_ref.
  def image_ref(app)
    deploy = app.deploys.where(status: :succeeded).order(created_at: :desc).first
    ref = deploy&.wokkud_image_ref if deploy&.builder == "wokkud"
    ref || ::Lifecycle::Ops.image_ref_from(
      app.lifecycle_ops.succeeded.where(kind: "stack.converge").order(:created_at).last&.params
    )
  end

  def adopt(app)
    dry = ENV["DRY_RUN"] == "1"
    server = app.server
    ref = image_ref(app)
    return puts("#{app.name}: no current image, skipped") if ref.blank?

    unless app.running? || app.stopped?
      return puts("#{app.name}: skipped (status #{app.status}; only running or stopped apps are adopted)")
    end

    cfg = begin
      dry ? Apps::Volumes.image_config(server, ref, pull: false) : Apps::Volumes.image_config(server, ref)
    rescue StandardError => e
      raise unless dry
      return puts("#{app.name} image not on host — dry run can't plan it (#{e.message})")
    end
    known = Array(app.storage_mounts) + Array(app.storage_mounts_ignored)
    paths = cfg[:volumes].map { |p| AppRecord.normalize_storage_path(p) }.uniq - known
    paths.select! { |p| Apps::StoragePaths.error_for(app, p, workdir: cfg[:workdir], custom: false).nil? }

    plan = []
    paths.each do |path|
      to = app.volume_name_for(path)
      if Apps::Volumes.exists?(server, to)
        puts "#{app.name} #{path} #{to}: destination exists — skipped, needs a human"
        next
      end
      from = Apps::Volumes.anonymous_source(server, app.name, path) || Apps::Volumes.newest_task_volume(server, app.name, path)
      puts "#{app.name} #{path} #{from ? "#{from}→#{to}" : "no source, folder only (#{to})"}#{' (dry run)' if dry}"
      plan << { path: path, from: from, to: to }
    end
    return puts("#{app.name}: nothing to do") if plan.empty?
    return puts("#{app.name}: dry run, no changes") if dry

    formation = ::Lifecycle::Ops.current_formation(app)
    was_running = app.running? && formation["web"].to_i > 0
    created = []
    stopped = false
    begin
      if was_running && plan.any? { |h| h[:from] }
        stopped = true # set before the call: a failed stop may still have half-applied
        ::Lifecycle::Ops.converge!(app, formation: ::Lifecycle::Ops.stop_formation(app), allow_empty: true, detect_volumes: false)
      end
      plan.select { |h| h[:from] }.each do |h|
        raise "source volume #{h[:from]} disappeared" unless Apps::Volumes.exists?(server, h[:from])
        created << h[:to] # before copy!: it creates the destination first
        r = Apps::Volumes.copy!(server, from: h[:from], to: h[:to])
        puts "#{app.name} #{h[:path]} #{h[:from]}→#{h[:to]} #{r[:files]} files #{r[:bytes]} bytes"
      end
      AppRecord.transaction do
        plan.each { |h| app.add_storage_folder!(h[:path], source: "detected") }
        app.update!(volumes_checked_image: ref)
      end
    rescue StandardError => e
      created.each do |n|
        Apps::Volumes.remove!(server, n)
      rescue StandardError => re
        puts "#{app.name}: could not remove #{n}: #{re.message}"
      end
      app.reload
      # Never converge here: a restart would boot on a fresh EMPTY anonymous
      # volume and hide the data. The app stays stopped for a human.
      plan.select { |h| h[:from] }.each { |h| puts "RECOVER #{app.name} #{h[:path]} source=#{h[:from]}" }
      return puts("#{app.name} FAILED (left stopped): #{e.message}")
    end
    restarted = was_running && restart(app, formation)
    puts "#{app.name}: adopted #{plan.size} folder(s)#{restarted ? ', restarted' : was_running ? ', NOT restarted' : ', left stopped'}"
  end

  def restart(app, formation)
    ::Lifecycle::Ops.converge!(app, formation: formation, allow_empty: true, detect_volumes: false)
    true
  rescue StandardError => e
    puts "#{app.name}: RESTART FAILED #{e.class}: #{e.message} — restart it by hand"
    false
  end
end

namespace :wokku do
  namespace :volumes do
    desc "Adopt throwaway volumes as data folders: wokku:volumes:adopt[app1 app2] (DRY_RUN=1, FORCE=1)"
    task :adopt, [ :apps ] => :environment do |_, args|
      VolumesAdopt.run(args[:apps].to_s.split)
    end
  end
end
