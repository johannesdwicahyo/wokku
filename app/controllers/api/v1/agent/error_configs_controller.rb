module Api
  module V1
    module Agent
      class ErrorConfigsController < BaseController
        def show
          builder = ::Errors::ConfigBuilder.new(@server)
          body = builder.as_json
          etag = %("#{Digest::SHA256.hexdigest(body.to_json)}")
          response.set_header("ETag", etag)
          return head :not_modified if request.headers["If-None-Match"] == etag

          render json: body
        end
      end
    end
  end
end
