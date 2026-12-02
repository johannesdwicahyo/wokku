require "rails_helper"
require "tmpdir"

# A host app (wokku.cloud) adds its own docs pages and sidebar sections
# through Wokku.config.docs_extra_root, without putting them in the engine.
RSpec.describe "Docs from a host app's extra root", type: :request do
  around do |ex|
    Dir.mktmpdir do |dir|
      root = Pathname(dir)
      root.join("content/id/panduan").mkpath
      root.join("content/id/panduan/upload-file.md").write(<<~MD)
        ---
        title: Upload file ke S3
        summary: Panduan upload untuk app kamu.
        ---
        ## Langkah pertama

        Aktifkan object storage.
      MD
      root.join("sidebar.id.yml").write(<<~YML)
        - title: Panduan
          icon: menu_book
          items:
            - title: Upload file ke S3
              path: panduan/upload-file
      YML

      original = Wokku.config.docs_extra_root
      Wokku.config.docs_extra_root = root
      ex.run
    ensure
      Wokku.config.docs_extra_root = original
    end
  end

  it "serves a host page and lists its sidebar section in that language" do
    get "/docs/panduan/upload-file", params: { lang: "id" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Upload file ke S3", "Aktifkan object storage.", 'href="/docs/panduan/upload-file')
  end

  it "falls back to the only language a host page exists in" do
    get "/docs/panduan/upload-file", params: { lang: "en" }
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Aktifkan object storage.")
  end

  it "does not add the Indonesian sidebar section to English docs" do
    get "/docs/getting-started/first-deploy", params: { lang: "en" }
    expect(response.body).not_to include('href="/docs/panduan/upload-file')
  end

  it "indexes host pages for search in their language" do
    get "/docs/search-index.json", params: { lang: "id" }
    expect(response.parsed_body.pluck("path")).to include("panduan/upload-file", "getting-started/first-deploy")
    get "/docs/search-index.json", params: { lang: "en" }
    expect(response.parsed_body.pluck("path")).not_to include("panduan/upload-file")
  end

  it "still prefers engine pages and 404s unknown paths" do
    get "/docs/getting-started/first-deploy", params: { lang: "id" }
    expect(response).to have_http_status(:ok)
    get "/docs/panduan/nope", params: { lang: "id" }
    expect(response).to have_http_status(:not_found)
  end
end
