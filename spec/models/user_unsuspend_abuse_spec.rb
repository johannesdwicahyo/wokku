require "rails_helper"

RSpec.describe User, "#unsuspend_abuse!" do
  let(:user) { users(:one) }

  before { user.update!(abuse_suspended_at: Time.current, abuse_repo_owners: [ "evil" ]) }

  it "clears the timestamp, keeps owners, returns true" do
    expect(Lifecycle::Ops).not_to receive(:converge!)
    expect(user.unsuspend_abuse!).to be(true)
    user.reload
    expect(user.abuse_suspended_at).to be_nil
    expect(user.abuse_repo_owners).to eq([ "evil" ])
  end
end
