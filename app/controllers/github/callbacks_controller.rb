module Github
  class CallbacksController < ApplicationController
    before_action :authenticate_user!

    FRESH_WINDOW = 15.minutes

    # GET /github/install: every in-app "Connect GitHub" link starts here.
    # GitHub passes `state` through to the callback, which must match this
    # session (blocks a forged callback planting an installation on a victim).
    def install
      session[:github_install_state] = state = SecureRandom.hex(16)
      redirect_to "#{GithubApp.installation_url}?state=#{state}", allow_other_host: true
    end

    # GitHub redirects here after install/configure with ?installation_id=,
    # which anyone can forge. With GITHUB_APP_CLIENT_ID/SECRET set (and the
    # App's "Request user authorization (OAuth) during installation" on),
    # GitHub also sends ?code= and we require the id in the user's
    # GET /user/installations. Interim rule while OAuth isn't configured:
    # accept only an installation the App can see that was created/updated in
    # the last 15 minutes (a human just installed it) and that no other Wokku
    # user holds. Follow-up: configure OAuth in prod, then drop the window.
    def create
      expected = session.delete(:github_install_state) # single use
      return refuse unless params[:state].present? && expected.present? &&
                           ActiveSupport::SecurityUtils.secure_compare(params[:state].to_s, expected.to_s)

      installation_id = params[:installation_id].to_s
      return refuse unless GithubApp.configured? && installation_id.match?(/\A[1-9]\d{0,18}\z/)

      installation_id = installation_id.to_i
      return refuse if User.where(github_installation_id: installation_id).where.not(id: current_user.id).exists?

      installation = GithubApp.app_client.installation(installation_id)
      verified =
        if GithubApp.oauth_configured?
          params[:code].present? && GithubApp.user_installation_ids(params[:code]).include?(installation_id)
        else
          installation.updated_at.present? && installation.updated_at >= FRESH_WINDOW.ago
        end
      return refuse unless verified

      current_user.update!(github_installation_id: installation_id, github_username: installation.account&.login)
      redirect_to dashboard_apps_path, notice: t("dashboard.github.install_connected")
    rescue ActiveRecord::RecordNotUnique # another user won the race for this id (unique index)
      refuse
    rescue Octokit::Error, Faraday::Error, JWT::EncodeError, OpenSSL::PKey::PKeyError, ArgumentError => e
      Rails.logger.warn("GitHub callback: refused installation #{installation_id}: #{e.class}")
      refuse
    end

    private

    def refuse
      redirect_to dashboard_apps_path, alert: t("dashboard.github.install_refused")
    end
  end
end
