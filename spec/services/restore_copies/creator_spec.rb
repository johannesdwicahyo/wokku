require "rails_helper"

RSpec.describe RestoreCopies::Creator do
  include ActiveJob::TestHelper

  let(:user)   { create(:user) }
  let(:server) { create(:server) }
  let(:app)    { create(:app_record, creator: user, server: server) }
  let(:source) { create(:database_service, server: server, status: :running) }
  let(:backup) { create(:backup, database_service: source, size_bytes: 1.megabyte) }

  before { AppDatabase.create!(app_record: app, database_service: source, alias_name: "DATABASE") }

  def refusal(msg) = raise_error(RestoreCopies::Refused, msg)

  it "passes for a healthy completed backup" do
    expect { described_class.check!(backup) }.not_to raise_error
  end

  it "refuses redis" do
    source.update!(service_type: "redis")
    expect { described_class.check!(backup) }.to refusal("Redis backups can't be restored to a copy.")
  end

  it "refuses a backup that is not completed" do
    backup.update!(status: "failed")
    expect { described_class.check!(backup) }.to refusal("Only completed backups can be restored.")
  end

  it "refuses an oversized backup" do
    backup.update!(size_bytes: 11.gigabytes)
    expect { described_class.check!(backup) }.to refusal("This backup is larger than 10 GB, too big for a temporary copy.")
  end

  it "refuses when the server disk is at 80%" do
    server.update!(vitals: { "disk_used_pct" => 80 })
    expect { described_class.check!(backup) }.to refusal("The server is low on disk right now. Try again later or contact support.")
  end

  it "refuses a source with no app" do
    AppDatabase.where(database_service: source).destroy_all
    expect { described_class.check!(backup) }.to refusal("Attach this database to an app first; the copy is shared with that app.")
  end

  it "refuses when a copy is already active" do
    create(:database_service, server: server, status: :running, restore_copy_source_id: source.id)
    expect { described_class.check!(backup) }.to refusal("This database already has a restored copy. Delete it or wait for it to expire.")
  end

  describe ".start!" do
    it "creates one creating copy and enqueues the job" do
      copy = nil
      expect { copy = described_class.start!(backup, user: user) }
        .to have_enqueued_job(RestoreCopyJob).with(kind_of(String), backup.id, user.id)
      expect(copy).to have_attributes(status: "creating", restore_copy_source_id: source.id,
                                      tier_name: "basic", server: server, creator: user, service_type: "postgres")
    end

    it "refuses a second call while the first copy is active" do
      described_class.start!(backup, user: user)
      expect { described_class.start!(backup, user: user) }.to refusal("This database already has a restored copy. Delete it or wait for it to expire.")
      expect(DatabaseService.restore_copies.count).to eq(1)
    end
  end
end
