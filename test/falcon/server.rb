# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2017-2026, by Samuel Williams.

require "server_context"
require "sus/fixtures/openssl/valid_certificate_context"
require "sus/fixtures/openssl/verified_certificate_context"

describe Falcon::Server do
	it "can build middleware with a cache" do
		app = lambda do |env|
			[200, {}, ["OK"]]
		end
		
		expect(subject.rack_middleware(app, cache: true)).to be_a(Async::HTTP::Cache::General)
	end
	
	it "compresses responses by default" do
		app = lambda do |env|
			[200, {}, ["OK"]]
		end
		
		expect(subject.rack_middleware(app, cache: false)).to be_a(Protocol::HTTP::ContentEncoding)
	end
	
	it "can build middleware without compression" do
		app = lambda do |env|
			[200, {}, ["OK"]]
		end
		
		expect(subject.rack_middleware(app, cache: false, compress: false)).to be_a(Protocol::Rack::Adapter::Generic)
		expect(subject.protocol_middleware(Protocol::HTTP::Middleware::Okay, cache: false, compress: false)).to be == Protocol::HTTP::Middleware::Okay
	end
	
	it "warns when using the deprecated middleware wrapper" do
		app = lambda do |env|
			[200, {}, ["OK"]]
		end
		
		verbose = $VERBOSE
		$VERBOSE = true
		
		expect(subject).to receive(:warn).and_return(nil)
		expect(subject.middleware(app, cache: true)).to be_a(Async::HTTP::Cache::General)
	ensure
		$VERBOSE = verbose
	end
	
	it "formats large statistics counts" do
		server = subject.allocate
		
		expect(server.send(:format_count, 1_001)).to be == "1.0K"
		expect(server.send(:format_count, 1_000_001)).to be == "1.0M"
	end
	
	include ServerContext
	
	with "http client" do
		let(:protocol) {Async::HTTP::Protocol::HTTP2}
		
		let(:app) do
			lambda do |env|
				request = Rack::Request.new(env)
				
				if request.post?
					[200, {}, ["POST: #{request.POST.inspect}"]]
				else
					[200, {}, ["Hello World"]]
				end
			end
		end
		
		with "GET /" do
			let(:response) {client.get("/")}
			
			it "generates successful response" do
				expect(response).to be(:success?)
				expect(response.read).to be == "Hello World"
			end
		end
		
		with "HEAD /" do
			let(:response) {client.head("/")}
			
			it "generates successful response" do
				expect(response).to be(:success?)
				expect(response.body).to be(:empty?)
				expect(response.body).to have_attributes(length: be == 11)
			end
		end
		
		it "can POST application/x-www-form-urlencoded" do
			response = client.post("/", {"content-type" => "application/x-www-form-urlencoded"}, ["hello=world"])
			
			expect(response).to be(:success?)
			expect(response.read).to be =~ /POST: {"hello"\s?=>\s?"world"}/
		end
		
		it "can POST multipart/form-data" do
			response = client.post("/", {"content-type" => "multipart/form-data; boundary=multipart"}, ["--multipart\r\n", "Content-Disposition: form-data; name=\"hello\"\r\n\r\n", "world\r\n", "--multipart--"])
			
			expect(response).to be(:success?)
			expect(response.read).to be =~ /POST: {"hello"\s?=>\s?"world"}/
		end
	end
	
	with "compression" do
		let(:app) do
			lambda do |env|
				[200, {"content-type" => "application/json"}, ["{\"hello\":\"world\"}" * 100]]
			end
		end
		
		let(:compress) {true}
		
		def make_server(endpoint)
			::Falcon::Server.new(::Falcon::Server.rack_middleware(app, cache: false, compress: compress), endpoint)
		end
		
		it "compresses the response" do
			response = client.get("/", {"accept-encoding" => "gzip"})
			
			expect(response.headers["content-encoding"]).to be == ["gzip"]
			response.finish
		end
		
		with "compress: false" do
			let(:compress) {false}
			
			it "does not compress the response" do
				response = client.get("/", {"accept-encoding" => "gzip"})
				
				expect(response.headers["content-encoding"]).to be_nil
				expect(response.read).to be == "{\"hello\":\"world\"}" * 100
			end
		end
	end
	
	with ::Rack::BodyProxy do
		let(:callback) {Proc.new{}}
		let(:content) {Array.new}
		
		let(:app) do
			lambda do |env|
				body = ::Rack::BodyProxy.new(content, &callback)
				
				[200, {}, body]
			end
		end
		
		it "should close non-empty body" do
			content << "Hello World"
			
			expect(callback).to receive(:call)
			
			expect(client.get("/").read).to be == "Hello World"
		end
		
		it "should close empty body" do
			expect(callback).to receive(:call)
			
			expect(client.get("/").read).to be == nil
		end
	end
	
	with "broken middleware" do
		let(:app) do
			lambda do |env|
				raise RuntimeError, "Middleware is broken"
			end
		end
		
		it "results in a 500 error if middleware raises an exception" do
			response = client.get("/", {})
			
			expect(response).not.to be(:success?)
			expect(response.status).to be == 500
			expect(response.read).to be =~ /RuntimeError: Middleware is broken/
		end
	end
	
	with "streaming response", timeout: nil do
		let(:app) do
			lambda do |env|
				body = proc do |stream|
					10.times do
						stream.write "Hello World!"
					end
				ensure
					stream.close
				end
				
				[200, {}, body]
			end
		end
		
		it "can stream response" do
			response = client.get("/")
			
			expect(response).to be(:success?)
			expect(response.status).to be == 200
			expect(response.read).to be =~ /Hello World!/
		end
	end
	
	with "utilization tracking" do
		let(:utilization_registry) {Async::Utilization::Registry.new}
		
		def make_server(endpoint)
			::Falcon::Server.new(middleware, endpoint, utilization_registry: utilization_registry)
		end
		
		let(:app) do
			lambda do |env|
				[200, {}, ["OK"]]
			end
		end
		
		it "decrements requests_active after response body is consumed" do
			expect(utilization_registry.metric(:requests_active).value).to be == 0
			
			response = client.get("/")
			expect(response.read).to be == "OK"
			
			expect(utilization_registry.metric(:requests_active).value).to be == 0
			expect(utilization_registry.metric(:requests_total).value).to be == 1
		end
		
		it "restores requests_active when delegate raises" do
			boom = Object.new
			def boom.call(_request)
				raise RuntimeError, "boom"
			end
			def boom.close
			end
			
			endpoint = Async::HTTP::Endpoint.parse("http://127.0.0.1:0", reuse_port: true)
			server = ::Falcon::Server.new(
				::Protocol::HTTP::Middleware.new(boom),
				endpoint,
				utilization_registry: utilization_registry
			)
			
			request = ::Protocol::HTTP::Request["GET", "/", {}]
			expect{server.call(request)}.to raise_exception(RuntimeError, message: be =~ /boom/)
			expect(utilization_registry.metric(:requests_active).value).to be == 0
			expect(utilization_registry.metric(:requests_total).value).to be == 1
		end
	end
end
