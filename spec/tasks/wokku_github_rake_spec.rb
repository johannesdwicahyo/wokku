require "rails_helper"
require "rake"

RSpec.describe "wokku:github:backfill_app_installations" do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("wokku:github:backfill_app_installations")
  end

  let(:app) { create(:app_record, github_repo_full_name: "octo/repo") }
  let(:client) { double }

  before do
    create(:team_membership, team: app.team, user: create(:user, github_installation_id: 42))
    allow(GithubApp).to receive(:app_client).and_return(client)
  end

  def run
    task = Rake::Task["wokku:github:backfill_app_installations"]
    task.reenable
    expect { task.invoke }.to output.to_stdout
  end

  it "records the installation when a teammate holds it, idempotently" do
    allow(client).to receive(:find_repository_installation).with("octo/repo").and_return(double(id: 42))
    run
    expect(app.reload.github_installation_id).to eq(42)
    run
    expect(client).to have_received(:find_repository_installation).once
  end

  it "leaves nil and names the app when no teammate holds the installation" do
    allow(client).to receive(:find_repository_installation).and_return(double(id: 99))
    task = Rake::Task["wokku:github:backfill_app_installations"]
    task.reenable
    expect { task.invoke }.to output(/#{app.name}: left nil.*\n.*0 app\(s\); 1 left nil/).to_stdout
    expect(app.reload.github_installation_id).to be_nil
  end

  it "rescues GitHub errors per app and carries on" do
    other = create(:app_record, team: app.team, github_repo_full_name: "octo/other")
    allow(client).to receive(:find_repository_installation).with("octo/repo").and_raise(Octokit::NotFound)
    allow(client).to receive(:find_repository_installation).with("octo/other").and_return(double(id: 42))
    run
    expect(app.reload.github_installation_id).to be_nil
    expect(other.reload.github_installation_id).to eq(42)
  end
end
