namespace :wokku do
  namespace :github do
    # Apps connected before app_records.github_installation_id existed trust any
    # teammate's installation (legacy fallback). Record the repo's installation
    # when a teammate holds it; otherwise leave nil and name the app. Idempotent.
    desc "Record the GitHub installation on apps connected before the column existed"
    task backfill_app_installations: :environment do
      set = 0
      left = []
      AppRecord.where.not(github_repo_full_name: nil).where(github_installation_id: nil).find_each do |app|
        id = GithubApp.app_client.find_repository_installation(app.github_repo_full_name).id.to_i
        if app.team.users.exists?(github_installation_id: id)
          app.update_column(:github_installation_id, id)
          set += 1
        else
          left << app.name
          puts "#{app.name}: left nil (no teammate holds installation #{id})"
        end
      rescue *GithubRepos::ERRORS => e
        left << app.name
        puts "#{app.name}: left nil (#{e.class})"
      end
      puts "Backfilled #{set} app(s); #{left.size} left nil"
    end
  end
end
