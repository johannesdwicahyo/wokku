namespace :wokku do
  namespace :networks do
    desc "Re-converge every running/crashed app with a current image so it joins its team network (BATCH=20, DRY_RUN=1)"
    task reconverge: :environment do
      $stdout.sync = true # stream progress through bin/kamal-write; SSH can drop mid-run
      batch = ENV["BATCH"].to_i
      batch = batch.positive? ? [ batch, 1000 ].min : 20
      dry = ENV["DRY_RUN"].present?
      done = failed = skipped = 0
      # Converges stay sequential; batching only groups the loads.
      AppRecord.find_each(batch_size: batch) do |app|
        unless (app.running? || app.crashed?) && Lifecycle::Ops.current_image_ref(app).present?
          skipped += 1
          next
        end
        if dry
          puts "would reconverge #{app.name}"
          done += 1
          next
        end
        begin
          Lifecycle::Ops.converge!(app)
          puts "ok #{app.name}"
          done += 1
        rescue StandardError => e
          puts "FAIL #{app.name}: #{e.message.lines.first.to_s.strip}"
          failed += 1
        end
      end
      puts "reconverged #{done}, failed #{failed}, skipped #{skipped}"
    end
  end
end
