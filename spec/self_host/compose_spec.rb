require "rails_helper"
require "yaml"

RSpec.describe "docker-compose.yml" do
  let(:compose) { YAML.load_file(File.expand_path("../../docker-compose.yml", __dir__)) }

  it "persists uploaded log blocks on the web service" do
    expect(compose["services"]["web"]["volumes"]).to include("storage:/rails/storage")
  end

  it "declares the storage volume" do
    expect(compose["volumes"]).to have_key("storage")
  end
end
