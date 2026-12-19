# frozen_string_literal: true

require "rails_helper"

RSpec.describe "PATCH /api/v1/apps/:id health check", type: :request do
  let(:user) { users(:one) }
  let(:app_record) { app_records(:one) }
  let(:headers) { { "Authorization" => "Bearer #{api_v1_token_for(user)}", "Content-Type" => "application/json" } }

  def patch_app(body)
    patch "/api/v1/apps/#{app_record.id}", params: body.to_json, headers: headers
  end

  it "moves auto -> path -> off, a path implying mode path and off clearing it" do
    expect(app_record.health_check_mode).to eq("auto")

    patch_app(health_check_path: "/up")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("health_check_mode" => "path", "health_check_path" => "/up")
    expect(response.parsed_body).to have_key("health_check_fallback_at").and have_key("health_check_fallback_reason")

    patch_app(health_check_mode: "off")
    expect(response.parsed_body).to include("health_check_mode" => "off", "health_check_path" => nil)

    patch_app(health_check_mode: "auto")
    expect(app_record.reload).to have_attributes(health_check_mode: "auto", health_check_path: nil)
  end

  it "rejects a path without a leading slash with 422 and the validation message" do
    patch_app(health_check_path: "up")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Health check path is invalid")
    expect(app_record.reload.health_check_mode).to eq("auto")
  end

  it "rejects an unknown mode with 422" do
    patch_app(health_check_mode: "sometimes")
    expect(response).to have_http_status(:unprocessable_entity)
  end
end
