module Apps
  # Restart an app by rotating its Swarm services via stack.converge
  # (restart:true forces the update).
  class Restarter
    # Returns false when the app was never deployed: nothing is running, and
    # the first deploy reads the env the caller just wrote. Raising here made
    # a dedicated-DB upgrade on a fresh app roll back — and the rollback's own
    # restart failed too (zenqo, 2026-12-06).
    def self.restart(app)
      # ::-prefixed — Apps::Lifecycle (cluster-B services) shadows the
      # top-level Lifecycle module from inside this namespace.
      ::Lifecycle::Ops.converge!(app, restart: true)
    rescue ::Lifecycle::Ops::NotDeployed => e
      Rails.logger.info("[Restarter] #{app.name} not restarted: #{e.message}")
      false
    end
  end
end
