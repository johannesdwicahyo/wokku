# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Dashboard backups restore to a copy", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { users(:two) }
  let(:database) { database_services(:two) }
  let(:destination) do
    database.server.create_backup_destination!(enabled: true, provider: "r2", bucket: "b", access_key_id: "AK", secret_access_key: "SK")
  end
  let!(:backup) { database.backups.create!(backup_destination: destination, status: "completed", s3_key: "k/x.gz") }

  before { sign_in user }

  it "shows the button for a postgres backup" do
    database.update_columns(service_type: "postgres")
    get "/dashboard/addons/#{database.id}/backups"
    expect(response.body).to include("Restore to a copy")
  end

  it "hides the button for redis" do
    database.update_columns(service_type: "redis")
    get "/dashboard/addons/#{database.id}/backups"
    expect(response.body).not_to include("Restore to a copy")
  end

  it "redirects with a notice on success" do
    copy = instance_double(DatabaseService)
    allow(RestoreCopies::Creator).to receive(:start!).with(backup, user: user).and_return(copy)
    post "/dashboard/addons/#{database.id}/backups/#{backup.id}/restore_copy"
    expect(response).to redirect_to("/dashboard/addons/#{database.id}/backups")
    expect(flash[:notice]).to match(/temporary copy.*deleted after 24 hours/)
  end

  it "redirects with the refusal as an alert" do
    allow(RestoreCopies::Creator).to receive(:start!).and_raise(RestoreCopies::Refused, "Redis backups can't be restored to a copy.")
    post "/dashboard/addons/#{database.id}/backups/#{backup.id}/restore_copy"
    expect(response).to redirect_to("/dashboard/addons/#{database.id}/backups")
    expect(flash[:alert]).to eq("Redis backups can't be restored to a copy.")
  end

  it "shows the expiry badge on a copy in the databases list" do
    copy = DatabaseService.create!(name: "x-restored-1", service_type: "postgres", server: database.server, status: :running,
                                   tier_name: "basic", shared: false, creator: user, restore_copy_source_id: database.id,
                                   restore_copy_expires_at: 3.hours.from_now - 1.minute)
    get "/dashboard/addons"
    expect(response.body).to include("Expires in 3h")
    expect(copy).to be_restore_copy
  end

  it "refuses a viewer without starting a copy" do
    viewer = User.create!(email: "viewer-rc@example.com", password: "password123456")
    TeamMembership.create!(user: viewer, team: teams(:two), role: :viewer)
    sign_in viewer
    expect(RestoreCopies::Creator).not_to receive(:start!)
    post "/dashboard/addons/#{database.id}/backups/#{backup.id}/restore_copy"
    expect(response).to redirect_to(root_path)
    expect(flash[:alert]).to match(/not authorized/i)
  end

  it "refuses another team's backup without starting a copy" do
    sign_in users(:one)
    expect(RestoreCopies::Creator).not_to receive(:start!)
    post "/dashboard/addons/#{database.id}/backups/#{backup.id}/restore_copy"
    expect(response).to redirect_to(root_path)
  end
end
