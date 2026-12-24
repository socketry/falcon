# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2018-2026, by Samuel Williams.
# Copyright, 2026, by Fletcher Dares.

require "falcon/middleware/proxy"

require "sus/fixtures/async"
require "sus/fixtures/console/captured_logger"
require "async/http/client"
require "async/http/endpoint"
require "async/service/environment"

describe Falcon::Middleware::Proxy do
	include Sus::Fixtures::Async::ReactorContext
	include Sus::Fixtures::Console::CapturedLogger
	
	def proxy_for(**options)
		Async::Service::Environment.build(**options).evaluator
	end
	
	let(:proxy) do
		subject.new(Falcon::Middleware::BadRequest, {
			"www.google.com" => proxy_for(authority: "www.google.com", endpoint: Async::HTTP::Endpoint.parse("https://www.google.com")),
			"www.yahoo.com" => proxy_for(authority: "www.yahoo.com", endpoint: Async::HTTP::Endpoint.parse("https://www.yahoo.com")),
		})
	end
	
	let(:headers) {Protocol::HTTP::Headers["accept" => "*/*"]}
	
	it "removes proxy authorization by default" do
		headers = Protocol::HTTP::Headers[
			"authorization" => "Bearer application",
			"proxy-authorization" => "Basic proxy",
		]
		proxy.prepare_headers(headers)
		expect(headers["authorization"]).to be == "Bearer application"
		expect(headers["proxy-authorization"]).to be_nil
	end
	
	it "removes hop-by-hop fields" do
		headers = Protocol::HTTP::Headers[[
			["connection", "keep-alive"],
			["keep-alive", "timeout=5"],
			["proxy-connection", "keep-alive"],
			["te", "trailers"],
			["transfer-encoding", "chunked"],
			["upgrade", "websocket"],
			["accept", "*/*"],
		]]
		proxy.prepare_headers(headers)
		expect(headers.fields).to be == [["accept", "*/*"]]
	end
	
	it "can select client based on authority" do
		request = Protocol::HTTP::Request.new("https", "www.google.com", "GET", "/", nil, headers, nil)
		
		expect(request).to receive(:remote_address).and_return(Addrinfo.ip("127.0.0.1"))
		
		response = proxy.call(request)
		response.finish
		
		expect(response).not.to be(:failure?)
		
		expect(request.headers["x-forwarded-for"]).to be == ["127.0.0.1"]
		
		proxy.close
	end
	
	it "defers if no host is available" do
		request = Protocol::HTTP::Request.new("www.groogle.com", "GET", "/", nil, headers, nil)
		
		response = proxy.call(request)
		response.finish
		
		expect(response).to be(:failure?)
		
		proxy.close
	end
	
	it "returns a bad gateway response if the upstream request fails" do
		request = Protocol::HTTP::Request.new("https", "www.google.com", "GET", "/", nil, headers, nil)
		client = Object.new
		
		expect(request).to receive(:remote_address).and_return(nil)
		expect(client).to receive(:call).and_raise(RuntimeError, "upstream failed")
		expect(proxy).to receive(:connect).and_return(client)
		
		response = proxy.call(request)
		
		expect(response.status).to be == 502
		expect(response.read).to be == "RuntimeError"
	end
	
	it "does not allow the connection header to remove headers added by the proxy" do
		headers = Protocol::HTTP::Headers[[
			["connection", "close, x-hop, X-Forwarded-For, x-forwarded-proto, forwarded, via"],
			["x-hop", "value"],
			["x-forwarded-for", "10.0.0.1"],
			["accept", "*/*"],
		]]
		request = Protocol::HTTP::Request.new("https", "www.google.com", "GET", "/", "HTTP/1.1", headers, nil)
		host = proxy_for(authority: "www.google.com", endpoint: Async::HTTP::Endpoint.parse("https://www.google.com"))
		
		expect(request).to receive(:remote_address).and_return(Addrinfo.ip("127.0.0.1"))
		
		proxy.prepare_request(request, host)
		
		# The headers received from the client are removed, but not those added by the proxy:
		expect(request.headers.fields).to be == [
			["accept", "*/*"],
			["x-forwarded-for", "127.0.0.1"],
			["x-forwarded-host", "www.google.com"],
			["x-forwarded-proto", "https"],
			["forwarded", "for=127.0.0.1;host=www.google.com;proto=https"],
			["via", "HTTP/1.1 Falcon::Middleware::Proxy"],
		]
	end
	
	it "quotes IPv6 addresses in the forwarded header" do
		host = proxy_for(authority: "www.google.com", endpoint: Async::HTTP::Endpoint.parse("https://www.google.com"))
		
		# The latter is an IPv4 client connected to a dual-stack IPv6 socket:
		["2001:db8::1", "::ffff:203.0.113.1"].each do |ip_address|
			request = Protocol::HTTP::Request.new("https", "www.google.com", "GET", "/", "HTTP/1.1", Protocol::HTTP::Headers.new, nil)
			expect(request).to receive(:remote_address).and_return(Addrinfo.ip(ip_address))
			
			proxy.prepare_request(request, host)
			
			expect(request.headers["x-forwarded-for"]).to be == [ip_address]
			expect(request.headers["forwarded"]).to be == ["for=\"[#{ip_address}]\";host=www.google.com;proto=https"]
		end
	end
	
	it "specifies the host after any given by the client" do
		headers = Protocol::HTTP::Headers[[["forwarded", "for=8.8.8.8;host=evil.test"], ["x-forwarded-host", "evil.test"]]]
		request = Protocol::HTTP::Request.new("https", "www.google.com:1234", "GET", "/", "HTTP/1.1", headers, nil)
		host = proxy_for(authority: "www.google.com", endpoint: Async::HTTP::Endpoint.parse("https://www.google.com"))
		
		expect(request).to receive(:remote_address).and_return(Addrinfo.ip("127.0.0.1"))
		
		proxy.prepare_request(request, host)
		
		# Applications use the last value:
		expect(request.headers["x-forwarded-host"].last).to be == "www.google.com"
		expect(request.headers["forwarded"].last).to be == "for=127.0.0.1;host=www.google.com;proto=https"
	end
	
	with "a scheme given by the client" do
		let(:host) {proxy_for(authority: "www.google.com", endpoint: Async::HTTP::Endpoint.parse("https://www.google.com"))}
		
		def prepare(proxy, scheme)
			request = Protocol::HTTP::Request.new(scheme, "www.google.com", "GET", "/", "HTTP/1.1", Protocol::HTTP::Headers.new, nil)
			expect(request).to receive(:remote_address).and_return(Addrinfo.ip("127.0.0.1"))
			
			proxy.prepare_request(request, host)
			
			return request.scheme, request.headers["x-forwarded-proto"], request.headers["forwarded"]
		end
		
		it "uses the scheme of the endpoint" do
			proxy = subject.new(Falcon::Middleware::BadRequest, {}, scheme: "http")
			
			["http", "https", "http, for=8.8.8.8;proto=https;host=evil.test"].each do |scheme|
				expect(prepare(proxy, scheme)).to be == ["http", ["http"], ["for=127.0.0.1;host=www.google.com;proto=http"]]
			end
		end
		
		it "removes the x-forwarded-ssl header" do
			request = Protocol::HTTP::Request.new("http", "www.google.com", "GET", "/", "HTTP/1.1", Protocol::HTTP::Headers[[["X-Forwarded-SSL", "on"]]], nil)
			expect(request).to receive(:remote_address).and_return(nil)
			
			proxy.prepare_request(request, host)
			
			expect(request.headers).not.to have_keys("x-forwarded-ssl")
		end
		
		it "only accepts known schemes if the scheme of the endpoint is not specified" do
			expect(prepare(proxy, "https")).to be == ["https", ["https"], ["for=127.0.0.1;host=www.google.com;proto=https"]]
			expect(prepare(proxy, "http")).to be == ["http", ["http"], ["for=127.0.0.1;host=www.google.com;proto=http"]]
			expect(prepare(proxy, "https, for=8.8.8.8")).to be == ["http", ["http"], ["for=127.0.0.1;host=www.google.com;proto=http"]]
		end
	end
	
	with "a TLS connection" do
		let(:io) {Struct.new(:hostname).new("www.google.com")}
		let(:stream) {Struct.new(:io).new(io)}
		let(:connection) {Struct.new(:stream).new(stream)}
		
		let(:request_class) do
			Class.new(Protocol::HTTP::Request) do
				attr_accessor :connection
			end
		end
		
		it "proxies requests for the negotiated host" do
			request = request_class.new("https", "www.google.com", "GET", "/", nil, headers, nil)
			request.connection = connection
			
			expect(request).to receive(:remote_address).and_return(nil)
			
			response = proxy.call(request)
			response.finish
			
			expect(response).not.to be(:failure?)
			
			proxy.close
		end
		
		it "rejects requests for a different host than was negotiated" do
			request = request_class.new("https", "www.yahoo.com", "GET", "/", nil, headers, nil)
			request.connection = connection
			
			expect(proxy).not.to receive(:connect)
			
			response = proxy.call(request)
			
			expect(response.status).to be == 421
			
			proxy.close
		end
		
		it "ignores the port and trailing dot in the authority" do
			request = request_class.new("https", "www.google.com.:443", "GET", "/", nil, headers, nil)
			request.connection = connection
			
			expect(request).to receive(:remote_address).and_return(nil)
			
			response = proxy.call(request)
			response.finish
			
			expect(response).not.to be(:failure?)
			
			proxy.close
		end
		
		it "proxies requests when the negotiated server name is an alias of the requested host" do
			google = proxy_for(authority: "google.com", endpoint: Async::HTTP::Endpoint.parse("https://www.google.com"))
			proxy = subject.new(Falcon::Middleware::BadRequest, {"google.com" => google, "www.google.com" => google})
			
			request = request_class.new("https", "google.com", "GET", "/", nil, headers, nil)
			request.connection = connection
			client = Object.new
			
			expect(request).to receive(:remote_address).and_return(nil)
			expect(client).to receive(:call).and_return(Protocol::HTTP::Response[200, {}, []])
			expect(proxy).to receive(:connect).and_return(client)
			
			response = proxy.call(request)
			
			expect(response.status).to be == 200
		end
		
		it "rejects requests when the negotiated server name is not a known host" do
			request = request_class.new("https", "www.google.com", "GET", "/", nil, headers, nil)
			request.connection = Struct.new(:stream).new(Struct.new(:io).new(Struct.new(:hostname).new("www.example.com")))
			
			expect(proxy).not.to receive(:connect)
			
			response = proxy.call(request)
			
			expect(response.status).to be == 421
		end
		
		it "proxies requests when the connection did not negotiate a server name" do
			request = request_class.new("https", "www.yahoo.com", "GET", "/", nil, headers, nil)
			request.connection = Struct.new(:stream).new(Struct.new(:io).new(Object.new))
			client = Object.new
			
			expect(request).to receive(:remote_address).and_return(nil)
			expect(client).to receive(:call).and_return(Protocol::HTTP::Response[200, {}, []])
			expect(proxy).to receive(:connect).and_return(client)
			
			response = proxy.call(request)
			
			expect(response.status).to be == 200
		end
	end
	
	it "logs proxy request details when preparing requests" do
		request = Protocol::HTTP::Request.new("https", "www.google.com", "GET", "/", "HTTP/1.1", headers, nil)
		host = proxy_for(authority: "www.google.com", endpoint: Async::HTTP::Endpoint.parse("https://www.google.com"))
		
		expect(request).to receive(:remote_address).and_return(nil)
		
		proxy.prepare_request(request, host)
		
		expect_console.to have_logged(
			severity: be == :debug,
			subject: be == proxy,
			message: be(:include?, "Request authority: www.google.com"),
		)
	end
end
