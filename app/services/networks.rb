# Per-team Docker overlay networks. Each team's apps and the datastores they
# use share `wokku-team-<team uuid>`; the old shared `wokku-services` network
# is attached too while WOKKU_NETWORK_LEGACY_ATTACH is not "0".
module Networks
  LEGACY = "wokku-services".freeze
  SHARED_PARENT_NAMES = (DatabaseProvisioner::SHARED_PARENTS.values + [ "dokku-shared-redis" ]).freeze
  # pending_destroy is the only "going away" status this model has.
  SKIP_STATUSES = %w[error pending_destroy].freeze

  module_function

  # Read on every call (no memoization) so it can be flipped without a restart.
  def legacy_attach?
    ENV["WOKKU_NETWORK_LEGACY_ATTACH"] != "0"
  end

  def for_team(team)
    "wokku-team-#{team.respond_to?(:id) ? team.id : team}"
  end

  def for_app(app)
    # team_id, not app.team: no per-app team load (cron heartbeat).
    ([ for_team(app.team_id) ] + (legacy_attach? ? [ LEGACY ] : [])).sort
  end

  def for_datastore(db)
    dbs = SHARED_PARENT_NAMES.include?(db.name) ? db.child_services.reject { |c| SKIP_STATUSES.include?(c.status) } : [ db ]
    nets = dbs.flat_map { |d| teams_of(d) }.compact.map { |t| for_team(t) }
    # Apps keep running on their old team network until a converge succeeds;
    # don't let a reconcile detach it from under them.
    nets += dbs.flat_map { |d| d.app_records.flat_map { |a| running_networks(a) } }
    nets << LEGACY if legacy_attach?
    nets.uniq.sort
  end

  # Team networks the app's tasks are on: from its latest SUCCEEDED converge.
  def running_networks(app)
    op = app.lifecycle_ops.where(kind: "stack.converge", status: :succeeded).order(:created_at, :id).last
    Array(op&.params&.dig("networks")).grep(/\Awokku-team-/)
  end

  # service.create/ensure params. The key is ALWAYS present: `networks: []`
  # means "change nothing" to the agent, an absent key means "legacy attach".
  def ensure_params(db)
    { networks: for_datastore(db) }.merge(legacy_attach? ? { network: LEGACY } : {})
  end

  def teams_of(db)
    db.app_records.map(&:team) + [ db.billing_team ]
  end
end
