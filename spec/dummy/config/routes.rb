# frozen_string_literal: true

Dummy::Application.routes.draw do
  get '/tenant_info' => 'tenants#show'
  get '/stream' => 'streaming#show'
  get '/stream_after_first_write' => 'streaming#after_first_write'
  root to: 'tenants#show'
end
