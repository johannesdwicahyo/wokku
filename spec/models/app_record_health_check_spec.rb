require "rails_helper"

RSpec.describe AppRecord, "health checks" do
  let(:server) { create(:server, auto_healthchecks_enabled: true) }
  let(:app) { create(:app_record, server: server, container_port: 3000) }

  describe "validations" do
    it "limits the mode" do
      expect(build(:app_record, health_check_mode: "bogus")).not_to be_valid
      %w[auto path off].each { |m| expect(build(:app_record, health_check_mode: m, health_check_path: "/up")).to be_valid }
    end

    it "requires a path in path mode" do
      expect(build(:app_record, health_check_mode: "path")).not_to be_valid
    end

    it "checks the path shape" do
      [ "up", "/a b", "/é", "/up\x7f", "/up\x00", "/#{'a' * 200}" ].each do |p|
        expect(build(:app_record, health_check_mode: "path", health_check_path: p)).not_to be_valid, p
      end
      [ "/up?x=1", "/healthz" ].each do |p|
        expect(build(:app_record, health_check_mode: "path", health_check_path: p)).to be_valid, p
      end
    end
  end

  describe "#health_params_for_converge" do
    it "is nil with the server flag off" do
      server.update!(auto_healthchecks_enabled: false)
      expect(app.health_params_for_converge).to be_nil
    end

    it "is nil for mode off, no port, or a custom healthcheck" do
      app.health_check_mode = "off"
      expect(app.health_params_for_converge).to be_nil
      app.health_check_mode = "auto"
      app.container_port = nil
      expect(app.health_params_for_converge).to be_nil
      app.container_port = 3000
      app.healthcheck_json = { "path" => "/x" }
      expect(app.health_params_for_converge).to be_nil
    end

    it "omits the path in auto mode and defaults the host to the platform address" do
      expect(app.health_params_for_converge).to eq(
        "mode" => "auto", "port" => 3000, "host" => "#{app.name}.#{Wokku.config.canonical_domain}")
    end

    it "includes the path in path mode and prefers a custom domain" do
      app.domains.create!(hostname: "shop.example.com")
      app.update!(health_check_mode: "path", health_check_path: "/up")
      expect(app.health_params_for_converge).to eq(
        "mode" => "path", "path" => "/up", "port" => 3000, "host" => "shop.example.com")
    end
  end
end
