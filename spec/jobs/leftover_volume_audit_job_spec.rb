require "rails_helper"

RSpec.describe LeftoverVolumeAuditJob do
  let(:server) { create(:server) }
  let(:other)  { create(:server) }

  before do
    create(:app_record, name: "blog", server: server, storage_mounts: [ "/data" ], storage_mounts_ignored: [ "/cache" ])
    # Same volume name on ANOTHER server doesn't own server's copy.
    create(:app_record, name: "shop", server: other, storage_mounts: [ "/data" ])
    allow(Apps::Volumes).to receive(:remove!)
    allow(Sentry).to receive(:capture_message)
    allow(Rails.logger).to receive(:warn)
    host_services({})
  end

  def host_services(map)
    allow(Hosts::Ssh).to receive(:new) do |s|
      instance_double(Hosts::Ssh, run_raw: map.fetch(s.id, []).map { |svc, app| "#{svc} #{app}" }.join("\n"))
    end
  end

  def host_volumes(map)
    allow(Apps::Volumes).to receive(:wokku_volumes) { |s| map.fetch(s.id, []) }
  end

  it "reports only unowned non-infra wokku- volumes, per server, and removes nothing" do
    host_volumes(server.id => %w[wokku-blog-data wokku-blog-cache wokku-buildkit-cache wokku-trivy-cache wokku-shop-data wokku-gone-uploads],
                 other.id => %w[wokku-shop-data])

    described_class.perform_now

    expect(Sentry).to have_received(:capture_message).once.with(
      /leftover volumes/i, hash_including(level: :warning, extra: { server.name => %w[wokku-gone-uploads wokku-shop-data] })
    )
    expect(Rails.logger).to have_received(:warn).with(/#{server.name}.*wokku-gone-uploads, wokku-shop-data/)
    expect(Apps::Volumes).not_to have_received(:remove!)
  end

  it "excludes exactly Apps::Volumes::INFRA" do
    host_volumes(server.id => Apps::Volumes::INFRA + %w[wokku-buildkit-cache2])
    described_class.perform_now
    expect(Sentry).to have_received(:capture_message).with(anything, hash_including(extra: { server.name => %w[wokku-buildkit-cache2] }))
  end

  it "stays quiet when every wokku- volume is owned or infra" do
    host_volumes(server.id => %w[wokku-blog-data wokku-buildkit-cache], other.id => %w[wokku-shop-data wokku-trivy-cache])
    described_class.perform_now
    expect(Sentry).not_to have_received(:capture_message)
    expect(Rails.logger).not_to have_received(:warn)
  end

  it "skips a server it can't reach and still audits the rest" do
    allow(Apps::Volumes).to receive(:wokku_volumes) do |s|
      raise Hosts::Ssh::CommandError.new("down", exit_code: 255, stderr: "") if s == server
      s == other ? %w[wokku-old-data] : []
    end
    described_class.perform_now
    expect(Sentry).to have_received(:capture_message).with(anything, hash_including(extra: { other.name => %w[wokku-old-data] }))
    expect(Rails.logger).to have_received(:warn).with(/couldn't list volumes on #{server.name}/)
  end

  it "reports wokku-managed services whose app no longer exists on that server" do
    host_volumes({})
    host_services(server.id => [ %w[wokku-blog-web blog], %w[wokku-gone-web gone], %w[wokku-shop-web shop] ],
                  other.id => [ %w[wokku-shop-web shop] ])

    described_class.perform_now

    expect(Sentry).to have_received(:capture_message).once.with(
      /orphaned services/i, hash_including(level: :warning, extra: { server.name => %w[wokku-gone-web wokku-shop-web] })
    )
  end

  it "lists only wokku.managed services, by their app label" do
    host_volumes({})
    ssh = instance_double(Hosts::Ssh, run_raw: "")
    allow(Hosts::Ssh).to receive(:new).and_return(ssh)
    described_class.perform_now
    expect(ssh).to have_received(:run_raw).with(a_string_including("label=wokku.managed=true", %({{index .Spec.Labels "wokku.app"}})), timeout: 30).at_least(:once)
  end
end
