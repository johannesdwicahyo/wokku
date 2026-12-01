# frozen_string_literal: true

# Caps the plan enforcer's :seats quota (the engine default is unlimited).
module SeatQuota
  def cap_seats(limit)
    enforcer = Wokku::Providers::NullPlanEnforcer.new
    allow(enforcer).to receive(:quota).and_call_original
    allow(enforcer).to receive(:quota).with(anything, :seats).and_return(limit)
    allow(Wokku.config).to receive(:plan_enforcer).and_return(enforcer)
  end
end

RSpec.configure { |c| c.include SeatQuota }
