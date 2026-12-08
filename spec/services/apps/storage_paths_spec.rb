# frozen_string_literal: true

require "rails_helper"

RSpec.describe Apps::StoragePaths do
  let(:app) { create(:app_record, name: "foo") }

  def err(path, **kw) = described_class.error_for(app, path, **kw)

  it "rejects bad paths" do
    [ "data", "/", "/etc/x", "/proc", "/a/../b", "/a\nb", "/#{'a' * 255}" ].each do |p|
      expect(err(p)).to be_present, "expected #{p.inspect} to error"
    end
  end

  it "accepts good paths" do
    expect(err("/var/lib/ghost/content")).to be_nil
  end

  it "enforces the 5 folder limit" do
    app.update!(storage_mounts: %w[/a /b /c /d /e])
    expect(err("/f")).to be_present
    app.update!(storage_mounts: %w[/a /b /c /d])
    expect(err("/data")).to be_nil
  end

  it "guards the workdir only for custom folders" do
    expect(err("/srv/site", workdir: "/srv/site")).to be_present
    expect(err("/srv", workdir: "/srv/site")).to be_present
    expect(err("/srv/site", workdir: "/srv/site", custom: false)).to be_nil
    expect(err("/srv", workdir: "/srv/site", custom: false)).to be_nil
    expect(err("/app", workdir: "/srv/site")).to be_present
    expect(err("/app", workdir: "/srv/site", custom: false)).to be_nil
  end

  it "guards common code dirs only for custom folders" do
    %w[/var/www /var /srv/app /usr/src/app].each do |p|
      expect(err(p)).to be_present, p
      expect(err(p, custom: false)).to be_nil, p
    end
  end

  it "allows data paths under /usr" do
    expect(err("/usr/share/elasticsearch/data", custom: false)).to be_nil
    expect(err("/usr/src/paperless/data", custom: false)).to be_nil
  end

  it "rejects non-canonical paths" do
    %w[//etc /./proc /etc//x].each { |p| expect(err(p)).to be_present, p }
    expect(err("/data/")).to be_nil
  end

  it "detects volume name collisions per server" do
    other = create(:app_record, name: "foo-bar", server: app.server, storage_mounts: [ "/data" ])
    expect(err("/bar-data")).to eq "conflicts with another app's volume"
    other.update!(server: create(:server))
    expect(err("/bar-data")).to be_nil
  end

  it "gives reasons in the request locale" do
    expect(I18n.with_locale(:id) { err("data") }).to eq "harus berupa path absolut"
    expect(I18n.with_locale(:id) { err("/etc") }).to eq "adalah folder sistem"
    expect(err("data")).to eq "must be an absolute path"
  end
end
