# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Template validation" do
  let(:registry) { TemplateRegistry.new }

  it "all templates have required fields" do
    registry.all.each do |template|
      expect(template[:name]).to be_present, "#{template[:slug]} missing name"
      expect(template[:slug]).to be_present, "template missing slug"
      expect(template[:category]).to be_present, "#{template[:slug]} missing category"
    end
  end

  it "all templates have docker-compose.yml" do
    registry.all.each do |template|
      path = TemplateRegistry::TEMPLATES_PATH.join(template[:slug], "docker-compose.yml")
      expect(File.exist?(path)).to be_truthy, "#{template[:slug]} missing docker-compose.yml"
    end
  end

  it "all docker_image templates reference an image" do
    # Framework starters (rails, django, nextjs, etc. — shipped 2026-05-12)
    # are git-deploy / buildpack templates and intentionally have no
    # `image:` line. Only validate the docker_image deploy method.
    registry.all.each do |template|
      path = TemplateRegistry::TEMPLATES_PATH.join(template[:slug], "docker-compose.yml")
      next unless File.exist?(path)
      content = File.read(path)
      next unless content.match?(/^#\s*deploy_method:\s*docker_image/)
      expect(content.include?("image:")).to be_truthy, "#{template[:slug]} has no image reference"
    end
  end

  # Security assessment 2026-11-19, F-04: a tag can be re-pointed by whoever
  # controls the image; a digest can't. Write it as name:tag@sha256:<digest>
  # (the tag stays for humans). Get the digest with
  #   docker buildx imagetools inspect <name:tag>   (the top-level "Digest:")
  it "pins every deployed image to an immutable digest" do
    registry.all.each do |template|
      image = template[:docker_image].to_s
      next if image.empty?
      expect(image).to match(/@sha256:[0-9a-f]{64}\z/), "#{template[:slug]} deploys #{image} without a sha256 digest"
    end
  end

  # Shlink starts one PHP worker per host CPU (36 on jkt-01) for web and for tasks,
  # which is killed at the 512 MB limit seconds after boot.
  it "caps Shlink's worker counts instead of sizing them from the host's CPUs" do
    env = registry.find("shlink")[:env]
    expect(env).to include("WEB_WORKER_NUM" => "4", "TASK_WORKER_NUM" => "2", "IS_HTTPS_ENABLED" => "true")
  end

  # Both were killed for memory on the 256 MB free box the template health check
  # deployed them to: Stirling's JVM (exit 137), LobeChat's Next server (heap OOM).
  it "requires at least the 1 GB box for Stirling PDF and LobeChat" do
    expect(%w[stirling-pdf lobechat].map { |slug| registry.find(slug)[:min_tier] }).to eq(%w[standard standard])
  end

  # Miniflux uses lib/pq, which demands SSL unless told otherwise; the add-on
  # Postgres has none ("pq: SSL is not enabled on the server", exit 1).
  it "turns off SSL for Miniflux's database connection" do
    expect(registry.find("miniflux")[:env]).to include("PGSSLMODE" => "disable")
  end

  # Without RUN_MIGRATIONS Miniflux never builds its tables and exits
  # ("schema is not up to date: current=v0 expected=v135"), and without
  # CREATE_ADMIN a new install has no account to log in with.
  it "runs Miniflux's migrations and creates its admin on first start" do
    miniflux = registry.find("miniflux")
    expect(miniflux[:env]).to include("RUN_MIGRATIONS" => "1", "CREATE_ADMIN" => "1", "ADMIN_USERNAME" => "admin")
    expect(miniflux[:generate_secrets]).to include("ADMIN_PASSWORD")
  end

  # Vikunja 2 refuses to start without service.publicurl, and its database
  # settings must come from the add-on, not a literal "postgres" host.
  it "wires Vikunja's public URL, secret and database from the platform" do
    vikunja = registry.find("vikunja")
    expect(vikunja[:set_url]).to include("VIKUNJA_SERVICE_PUBLICURL")
    expect(vikunja[:generate_secrets]).to include("VIKUNJA_SERVICE_SECRET")
    expect(vikunja[:postgres_components]).to eq("VIKUNJA_DATABASE_")
    expect(vikunja[:env].keys).not_to include("VIKUNJA_DATABASE_HOST", "VIKUNJA_SERVICE_JWTSECRET", "VIKUNJA_SERVICE_FRONTENDURL")
  end

  # The image is the bare binary running as uid 1000 and /app/vikunja is
  # root-owned ("mkdir /app/vikunja/files: permission denied"); the files were
  # never a volume either. /tmp is the one folder the image gives uid 1000,
  # and Docker copies that ownership into a new volume mounted there.
  it "keeps Vikunja's files in a volume at /tmp, which uid 1000 can write" do
    vikunja = registry.find("vikunja")
    expect(vikunja[:storage_mounts]).to eq([ "/tmp" ])
    expect(vikunja[:env]).to include("VIKUNJA_FILES_BASEPATH" => "/tmp/files")
  end

  # Shlink's Docker docs list DEFAULT_DOMAIN as mandatory: short links use it.
  it "sets Shlink's DEFAULT_DOMAIN to the app's host" do
    expect(registry.find("shlink")[:set_host]).to include("DEFAULT_DOMAIN")
  end

  # HedgeDoc before 1.12.3 crashes at boot ("reading 'dbURL'") whenever
  # DATABASE_URL is set, because the image's config.json is empty. The
  # compose host "postgres" doesn't exist here; the add-on is DATABASE_URL.
  it "runs a HedgeDoc that boots with DATABASE_URL, and points it at the add-on" do
    hedgedoc = registry.find("hedgedoc")
    expect(hedgedoc[:docker_image]).to start_with("quay.io/hedgedoc/hedgedoc:1.12.3@")
    expect(hedgedoc[:alias_env]).to eq("CMD_DB_URL" => "DATABASE_URL")
    expect(hedgedoc[:set_host]).to include("CMD_DOMAIN")
    expect(hedgedoc[:generate_secrets]).to include("CMD_SESSION_SECRET")
    expect(hedgedoc[:env]).to include("CMD_PROTOCOL_USESSL" => "true", "CMD_URL_ADDPORT" => "false")
    expect(hedgedoc[:env].keys).not_to include("CMD_DB_URL", "CMD_DOMAIN", "CMD_SESSION_SECRET")
  end

  # Tandoor's boot script waits on POSTGRES_HOST; the compose host "postgres"
  # doesn't exist here, so it gave up after 100 s and crash-looped.
  it "wires Tandoor's database and secret from the platform" do
    tandoor = registry.find("tandoor-recipes")
    expect(tandoor[:postgres_components]).to eq("POSTGRES_")
    expect(tandoor[:alias_env]).to eq("POSTGRES_DB" => "POSTGRES_DATABASE")
    expect(tandoor[:generate_secrets]).to include("SECRET_KEY")
    expect(tandoor[:env].keys).not_to include("POSTGRES_HOST", "POSTGRES_PASSWORD", "SECRET_KEY")
  end

  # Tandoor 2.x's nginx listens on TANDOOR_PORT, 80 when unset; the router
  # sends traffic to the template's port (8080), so it answered 502.
  it "makes Tandoor listen on the port the template routes to" do
    tandoor = registry.find("tandoor-recipes")
    expect(tandoor[:env]).to include("TANDOOR_PORT" => tandoor[:container_port].to_s)
  end

  # Tandoor 2.x allows no hosts unless ALLOWED_HOSTS is set (every request
  # answered 400), and Django rejects HTTPS form posts from an origin it
  # doesn't trust, so sign-in needs CSRF_TRUSTED_ORIGINS.
  it "lets Tandoor serve, and accept sign-ins on, the app's own address" do
    tandoor = registry.find("tandoor-recipes")
    expect(tandoor[:set_host]).to include("ALLOWED_HOSTS")
    expect(tandoor[:set_url]).to include("CSRF_TRUSTED_ORIGINS")
  end

  # Semaphore's wrapper waits on SEMAPHORE_DB_HOST; the compose host "postgres"
  # doesn't exist here, so it looped on "nc: bad address 'postgres'".
  it "wires Semaphore's database and secrets from the platform" do
    semaphore = registry.find("semaphore")
    expect(semaphore[:postgres_components]).to eq("SEMAPHORE_DB_")
    expect(semaphore[:alias_env]).to eq("SEMAPHORE_DB_PASS" => "SEMAPHORE_DB_PASSWORD", "SEMAPHORE_DB" => "SEMAPHORE_DB_DATABASE")
    expect(semaphore[:env]).to include("PGSSLMODE" => "disable")
    expect(semaphore[:generate_secrets]).to include("SEMAPHORE_ADMIN_PASSWORD", "SEMAPHORE_ACCESS_KEY_ENCRYPTION")
    expect(semaphore[:env].keys).not_to include("SEMAPHORE_DB_HOST", "SEMAPHORE_DB_PASS", "SEMAPHORE_ADMIN_PASSWORD", "SEMAPHORE_ACCESS_KEY_ENCRYPTION")
  end

  # Listmonk read its database from config.toml defaults (localhost:5432) and
  # never builds its tables unless started with --install.
  it "points Listmonk at the add-on and installs its schema on first start" do
    listmonk = registry.find("listmonk")
    expect(listmonk[:postgres_components]).to eq("LISTMONK_db__")
    expect(listmonk[:env]).to include("LISTMONK_db__ssl_mode" => "disable", "LISTMONK_app__address" => "0.0.0.0:9000", "LISTMONK_ADMIN_USER" => "admin")
    expect(listmonk[:generate_secrets]).to include("LISTMONK_ADMIN_PASSWORD")
    expect(listmonk[:command]).to include("--install --idempotent --yes").and include("exec ./listmonk")
  end

  # Mattermost uses lib/pq, which demands SSL unless told otherwise
  # ("pq: SSL is not enabled on the server").
  it "turns off SSL for Mattermost's database connection" do
    mattermost = registry.find("mattermost")
    expect(mattermost[:env]).to include("PGSSLMODE" => "disable")
    expect(mattermost[:env].keys).not_to include("MM_SQLSETTINGS_DATASOURCE")
  end

  # Maybe's entrypoint runs db:prepare, which aborts without secret_key_base.
  it "gives Maybe a secret_key_base and runs it self-hosted" do
    maybe = registry.find("maybe")
    expect(maybe[:generate_secrets]).to include("SECRET_KEY_BASE")
    expect(maybe[:env]).to include("SELF_HOSTED" => "true")
  end

  # Rallly validates its env at boot: SECRET_PASSWORD (32+ chars),
  # SUPPORT_EMAIL and NEXT_PUBLIC_BASE_URL are required.
  it "gives Rallly the settings its boot check requires" do
    rallly = registry.find("rallly")
    expect(rallly[:generate_secrets]).to include("SECRET_PASSWORD")
    expect(rallly[:set_url]).to include("NEXT_PUBLIC_BASE_URL")
    expect(rallly[:env]["SUPPORT_EMAIL"]).to match(/\A[^@\s]+@[^@\s]+\.[a-z]+\z/)
  end

  # Home Assistant answers 400 to any proxied request unless its configuration.yaml
  # trusts the proxy (Caddy reaches it over a private Docker network). The start
  # command seeds that file on first boot only, then hands over to the image's /init.
  it "seeds Home Assistant's config to trust the platform proxy on first boot, and never overwrites it" do
    command = registry.find("homeassistant")[:command]
    expect(command).to end_with("exec /init")

    Dir.mktmpdir do |dir|
      script = command.gsub("/config/", "#{dir}/").sub(/exec \/init\z/, "true")
      expect(system("/bin/sh", "-c", script)).to be(true)
      config = YAML.safe_load(File.read(File.join(dir, "configuration.yaml")))
      expect(config).to include("default_config")
      expect(config["http"]).to include("use_x_forwarded_for" => true)
      expect(config["http"]["trusted_proxies"]).to include("10.0.0.0/8", "172.16.0.0/12")
      expect(File.read(File.join(dir, "automations.yaml")).strip).to eq("[]")

      File.write(File.join(dir, "configuration.yaml"), "mine: true\n")
      expect(system("/bin/sh", "-c", script)).to be(true)
      expect(File.read(File.join(dir, "configuration.yaml"))).to eq("mine: true\n")
    end
  end
end
