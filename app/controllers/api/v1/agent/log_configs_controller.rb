module Api
  module V1
    module Agent
      class LogConfigsController < BaseController
        def show
          body, etag = ::Logs::ConfigBuilder.new(@server).body_and_etag
          response.set_header("ETag", etag)
          return head :not_modified if request.headers["If-None-Match"] == etag

          render json: body
        end
      end
    end
  end
end
