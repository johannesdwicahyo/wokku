require "rails_helper"

RSpec.describe Preview::Comment::GithubAdapter do
  let(:team) { create(:team) }
  let!(:membership) { create(:team_membership, team: team, user: create(:user, github_installation_id: 42)) }
  let(:parent) { create(:app_record, team: team, github_repo_full_name: "octo/repo") }
  let(:client) { double(add_comment: double(id: 5)) }

  it "comments through the app's recorded installation" do
    parent.update_column(:github_installation_id, 7)
    expect(GithubApp).to receive(:new).with(7).and_return(double(client: client))
    expect(described_class.new(parent).add(pr_number: 1, body: "hi")).to eq(5)
  end

  it "falls back to a teammate's installation for legacy apps" do
    expect(GithubApp).to receive(:new).with(42).and_return(double(client: client))
    described_class.new(parent).add(pr_number: 1, body: "hi")
  end

  it "returns nil when no installation is known" do
    membership.user.update!(github_installation_id: nil)
    expect(described_class.new(parent).add(pr_number: 1, body: "hi")).to be_nil
  end
end
