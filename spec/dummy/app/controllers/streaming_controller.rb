# frozen_string_literal: true

# Minimal ActionController::Live action used by
# spec/integration/v4/live_streaming_spec.rb to verify that queries
# executed inside the streaming thread route to the tenant the request
# entered with. The action queries User.count once, writes a single SSE
# data frame with the tenant name plus row count, and closes the stream.
class StreamingController < ApplicationController
  include ActionController::Live

  def show
    response.headers['Content-Type'] = 'text/event-stream'
    response.headers['Cache-Control'] = 'no-cache'

    payload = { tenant: Apartment::Tenant.current, user_count: User.count }
    response.stream.write("data: #{payload.to_json}\n\n")
  ensure
    response.stream.close
  end

  # Queries only after the first write. The first write commits the response,
  # which lets the request thread return up the Rack stack while this thread
  # keeps streaming. The spec's app wrapper pushes onto the queue in
  # RETURNED_ENV_KEY once Rails.application.call has returned, so the query
  # below runs strictly after the elevator's #call has returned.
  RETURNED_ENV_KEY = 'apartment.spec.request_returned'

  def after_first_write
    response.headers['Content-Type'] = 'text/event-stream'
    response.headers['Cache-Control'] = 'no-cache'

    response.stream.write("data: #{{ frame: 'first' }.to_json}\n\n")
    request.env.fetch(RETURNED_ENV_KEY).pop(timeout: 5)

    payload = { tenant: Apartment::Tenant.current, user_count: User.count }
    response.stream.write("data: #{payload.to_json}\n\n")
  ensure
    response.stream.close
  end
end
