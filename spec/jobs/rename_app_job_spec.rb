# frozen_string_literal: true

require "rails_helper"

RSpec.describe RenameAppJob do
  let(:user) { create(:user) }
  let(:app) { create(:app_record, name: "old-name", creator: user) }

  it "renames and logs app.renamed" do
    expect_any_instance_of(Apps::Lifecycle::Renamer).to receive(:call!).with("new-name") { app.update!(name: "new-name"); app }
    described_class.perform_now(app.id, "new-name", user.id)
    act = Activity.find_by(action: "app.renamed")
    expect(act.metadata).to include("old_name" => "old-name", "new_name" => "new-name")
  end

  it "logs app.rename_failed and does not raise (never replayed)" do
    allow_any_instance_of(Apps::Lifecycle::Renamer).to receive(:call!).and_raise(RuntimeError, "copy failed")
    allow(Sentry).to receive(:capture_exception)
    expect { described_class.perform_now(app.id, "new-name", user.id) }.not_to raise_error
    act = Activity.find_by(action: "app.rename_failed")
    expect(act.metadata).to include("new_name" => "new-name", "error" => "copy failed")
    expect(Sentry).to have_received(:capture_exception)
  end

  it "is a no-op for a deleted app" do
    expect { described_class.perform_now("00000000-0000-0000-0000-000000000000", "x1", user.id) }.not_to raise_error
  end
end
