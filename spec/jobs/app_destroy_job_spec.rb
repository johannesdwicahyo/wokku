require "rails_helper"

RSpec.describe AppDestroyJob, type: :job do
  it "destroys the app through Apps::Destroyer" do
    app = create(:app_record)
    expect(Apps::Destroyer).to receive(:call).with(app, progress: an_instance_of(Apps::DeletionProgress), strict_teardown: true).and_call_original
    allow(Wokku.config.dns_provider).to receive(:delete_app_record)
    allow(Git::BareRepo).to receive(:new).and_return(instance_double(Git::BareRepo, remove!: true))
    described_class.perform_now(app.id)
    expect(AppRecord.where(id: app.id)).not_to exist
  end

  it "retries a failed stack teardown later, keeping the app" do
    app = create(:app_record)
    allow(Apps::Destroyer).to receive(:call).and_raise(Apps::Destroyer::TeardownFailed, "slow")
    expect { described_class.perform_now(app.id) }.to have_enqueued_job(described_class).with(app.id, 2)
    expect(AppRecord.where(id: app.id)).to exist
  end

  it "on the last attempt deletes anyway (non-strict), so a dead host can't make an app undeletable" do
    app = create(:app_record)
    expect(Apps::Destroyer).to receive(:call)
      .with(app, progress: anything, strict_teardown: false)
      .and_return(Apps::Destroyer::Result.new(destroyed_db_names: [], warnings: []))
    described_class.perform_now(app.id, described_class::TEARDOWN_ATTEMPTS)
  end

  it "is a no-op when the app is already gone" do
    expect(Apps::Destroyer).not_to receive(:call)
    described_class.perform_now(SecureRandom.uuid)
  end

  it "retries later when a deploy started meanwhile" do
    app = create(:app_record)
    app.deploys.create!(status: :building)
    expect { described_class.perform_now(app.id) }.to have_enqueued_job(described_class).with(app.id)
    expect(AppRecord.where(id: app.id)).to exist
  end
end
