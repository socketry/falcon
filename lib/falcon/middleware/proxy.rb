# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2018-2026, by Samuel Williams.
# Copyright, 2026, by Fletcher Dares.

require "async/http/client"
require "protocol/http/headers"
require "protocol/http/middleware"

require "console/event/failure"

module Falcon
	# @namespace
	module Middleware
		# A static middleware which always returns a 400 bad request response.
		module BadRequest
			# Handle a request by returning a 400 bad request response.
			# @parameter request [Protocol::HTTP::Request] The incoming request.
			# @returns [Protocol::HTTP::Response] A 400 bad request response.
			def self.call(request)
				return Protocol::HTTP::Response[400, {}, []]
			end
			
			# Close any resources used by this middleware.
			def self.close
			end
		end
		
		# A HTTP middleware for proxying requests to a given set of hosts.
		# Typically used for implementing virtual servers.
		class Proxy < Protocol::HTTP::Middleware
			FORWARDED = "forwarded"
			X_FORWARDED_FOR = "x-forwarded-for"
			X_FORWARDED_HOST = "x-forwarded-host"
			X_FORWARDED_PROTO = "x-forwarded-proto"
			X_FORWARDED_SSL = "x-forwarded-ssl"
			
			VIA = "via"
			CONNECTION = "connection"
			
			# HTTP hop headers which *should* not be passed through the proxy (RFC 9110 Section 7.6.1).
			HOP_HEADERS = [
				"connection",
				"keep-alive",
				"proxy-connection",
				"public",
				"proxy-authenticate",
				"proxy-authorization",
				"te",
				"transfer-encoding",
				"upgrade",
			]
			
			# Initialize the proxy middleware.
			# @parameter app [Protocol::HTTP::Middleware] The middleware to use if a request can't be proxied.
			# @parameter hosts [Hash(String, Service::Proxy)] The host applications to proxy to.
			# @parameter scheme [String | Nil] The scheme of the endpoint which receives the requests, e.g. `https`. If not specified, the scheme given by the client is used, provided it is `http` or `https`.
			def initialize(app, hosts, scheme: nil)
				super(app)
				
				@scheme = scheme
				
				@server_context = nil
				
				@hosts = hosts
				@clients = {}
				
				@count = 0
			end
			
			# The number of requests that have been proxied.
			# @attribute [Integer]
			attr :count
			
			# Close all the connections to the upstream hosts.
			def close
				@clients.each_value(&:close)
				
				super
			end
			
			# Establish a connection to the specified upstream endpoint.
			# @parameter endpoint [Async::HTTP::Endpoint]
			def connect(endpoint)
				@clients[endpoint] ||= Async::HTTP::Client.new(endpoint)
			end
			
			# Lookup the appropriate host for the given request.
			# @parameter request [Protocol::HTTP::Request]
			# @returns [Service::Proxy]
			def lookup(request)
				# Trailing dot and port is ignored/normalized.
				if authority = request.authority&.sub(/(\.)?(:\d+)?$/, "")
					return @hosts[authority]
				end
			end
			
			# The server name negotiated by TLS for the connection the request arrived on, if any.
			# @parameter request [Protocol::HTTP::Request]
			# @returns [String | Nil]
			def negotiated_hostname(request)
				if request.respond_to?(:connection)
					io = request.connection&.stream&.io
					
					if io.respond_to?(:hostname)
						return io.hostname
					end
				end
			end
			
			# Whether the request was sent on a TLS connection negotiated for a different host. Each host may have its own TLS configuration (e.g. client certificate verification), which must not be bypassed by sending a request for one host on a connection established with another host's server name.
			# @parameter request [Protocol::HTTP::Request]
			# @parameter host [Service::Proxy] The host selected from the request authority.
			# @returns [Boolean]
			def misdirected?(request, host)
				if hostname = negotiated_hostname(request)
					# The server name selects the host (and TLS configuration) during the handshake, so it is compared with the host selected by the request authority, rather than with the authority itself, which may be an alias:
					return !@hosts[hostname].equal?(host)
				end
				
				return false
			end
			
			# Prepare the headers to be sent to an upstream host.
			# In particular, we delete all connection and hop headers.
			def prepare_headers(headers)
				if connection = headers[CONNECTION]
					headers.extract(connection)
				end
				
				headers.extract(HOP_HEADERS)
			end
			
			# Determine the scheme to report to the upstream host.
			#
			# SECURITY: The request scheme is controlled by the client, using the HTTP/2 `:scheme` pseudo-header or an absolute HTTP/1 request target, and can contain arbitrary text. It must not be copied into the `forwarded` and `x-forwarded-proto` headers.
			#
			# @parameter request [Protocol::HTTP::Request]
			# @returns [String | Nil] The scheme.
			def scheme_for(request)
				if @scheme
					@scheme
				elsif scheme = request.scheme
					# Don't trust the client if it gives an unknown scheme:
					scheme == "https" ? "https" : "http"
				end
			end
			
			# Prepare the request to be proxied to the specified host.
			# In particular, we set appropriate {VIA}, {FORWARDED}, {X_FORWARDED_FOR} and {X_FORWARDED_PROTO} headers.
			def prepare_request(request, host)
				forwarded = []
				
				Console.debug(self) do |buffer|
					buffer.puts "Request authority: #{request.authority}"
					buffer.puts "Host authority: #{host.authority}"
					buffer.puts "Request: #{request.method} #{request.path} #{request.version}"
					buffer.puts "Request headers: #{request.headers.inspect}"
				end
				
				# SECURITY: This must happen before adding any headers below. The `connection` header is controlled by the client, and lists further headers to remove, so e.g. `connection: x-forwarded-for` would otherwise remove the header added by the proxy.
				self.prepare_headers(request.headers)
				
				# The authority of the request must match the authority of the endpoint we are proxying to, otherwise SNI and other things won't work correctly.
				request.authority = host.authority
				
				if address = request.remote_address
					ip_address = address.ip_address
					request.headers.add(X_FORWARDED_FOR, ip_address)
					
					# IPv6 addresses must be enclosed in brackets and quoted (RFC 7239 Section 6):
					if address.ipv6?
						forwarded << "for=\"[#{ip_address}]\""
					else
						forwarded << "for=#{ip_address}"
					end
				end
				
				# Always specify the host, otherwise the application would use one given by the client. This is the configured authority, not the one requested, as the latter can include any port:
				request.headers.add(X_FORWARDED_HOST, host.authority)
				forwarded << "host=#{host.authority}"
				
				# Rack prefers this over `x-forwarded-proto`, so don't allow the client to set it:
				request.headers.delete(X_FORWARDED_SSL)
				
				if scheme = request.scheme = self.scheme_for(request)
					request.headers.add(X_FORWARDED_PROTO, scheme)
					forwarded << "proto=#{scheme}"
				end
				
				unless forwarded.empty?
					request.headers.add(FORWARDED, forwarded.join(";"))
				end
				
				request.headers.add(VIA, "#{request.version} #{self.class}")
				
				return request
			end
			
			# Proxy the request if the authority matches a specific host.
			# @parameter request [Protocol::HTTP::Request]
			def call(request)
				if host = lookup(request)
					# RFC 9110 §7.4: the server is not able to produce an authoritative response for the target URI on this connection.
					if misdirected?(request, host)
						return Protocol::HTTP::Response[421, {}, []]
					end
					
					@count += 1
					
					request = self.prepare_request(request, host)
					
					client = connect(host.endpoint)
					
					client.call(request)
				else
					super
				end
			rescue => error
				Console::Event::Failure.for(error).emit(self)
				return Protocol::HTTP::Response[502, {"content-type" => "text/plain"}, [error.class.name]]
			end
			
		end
	end
end
