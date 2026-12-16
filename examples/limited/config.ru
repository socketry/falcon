# frozen_string_literal: true

require "falcon/limiter/long_task"

run do |env|
	if env["PATH_INFO"] == "/io"
		# Release the connection token while waiting on I/O, so that this worker can accept another connection:
		Falcon::Limiter::LongTask.current&.start
	end
	
	# Simulated work. Without a long task, the request is treated as "CPU-bound" and holds the connection token until it completes:
	sleep(1)
	
	[200, {"content-type" => "text/plain"}, ["Hello World\n"]]
end
