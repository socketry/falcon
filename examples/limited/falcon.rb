#!/usr/bin/env falcon-host
# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2025-2026, by Samuel Williams.

require "falcon/environment/rack"
require "falcon/limiter/environment"

service "limited.localhost" do
	include Falcon::Environment::Rack
	include Falcon::Limiter::Environment
	
	# The number of connections each worker will accept concurrently (excluding long tasks):
	limiter_maximum_connections 1
	
	# The number of long tasks (e.g. I/O-bound requests) each worker will run concurrently:
	limiter_maximum_long_tasks 4
	
	count 1
	
	url "http://localhost:8080"
	
	endpoint do
		::Async::HTTP::Endpoint.parse(url).with(wrapper: limiter_wrapper, **endpoint_options)
	end
end
