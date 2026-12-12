require "rails_helper"

RSpec.describe Apps::Destroyer, "log cleanup" do
  let(:root) { Pathname.new(Dir.mktmpdir) }
  let(:app) { create(:app_record) }

  before { stub_const("ENV", ENV.to_hash.merge("WOKKU_LOGS_STORE" => root.to_s)) }
  after { FileUtils.rm_rf(root) }

  it "removes the app's log blocks, directory and drains" do
    FileUtils.mkdir_p(root.join(app.id.to_s, "2026-12-10"))
    File.write(root.join(app.id.to_s, "2026-12-10/a.gz"), "x")
    create(:log_block, app_record: app)
    allow(Logs::Destination).to receive(:public?).and_return(true)
    drain = create(:log_drain, app_record: app)

    result = described_class.call(app)

    expect(result.warnings).to be_empty
    expect(LogBlock.where(app_record_id: app.id)).to be_empty
    expect(root.join(app.id.to_s)).not_to exist
    expect(LogDrain.exists?(drain.id)).to be false
  end
end
