# Limited Example

This example shows how to limit the number of connections each worker will accept concurrently, using [falcon-limiter](https://github.com/socketry/falcon-limiter).

Limiting connections prevents a worker from accepting more requests than it can process efficiently (e.g. CPU-bound requests which would otherwise contend with each other and increase latency), leaving them in the listen queue for other workers to accept. I/O-bound requests can start a `Falcon::Limiter::LongTask`, which releases the connection token so that the worker can accept another connection while waiting.

## Configuration

`falcon.rb` includes `Falcon::Limiter::Environment` and configures:

- `limiter_maximum_connections`: The number of connections each worker will accept concurrently (`1`).
- `limiter_maximum_long_tasks`: The number of long tasks each worker will run concurrently (`4`).
- `count`: A single worker, so that the behavior is predictable.

The endpoint is wrapped with `limiter_wrapper`, which acquires a connection token before accepting each connection.

## Usage

Install the dependencies and start the server:

```console
> bundle install
> bundle exec falcon host falcon.rb
```

### CPU-bound Requests

The default path simulates a CPU-bound request which holds the connection token until it completes, so concurrent requests are processed one at a time:

```console
> time (for i in 1 2 3 4; do curl -s http://localhost:8080/ & done; wait)
Hello World
Hello World
Hello World
Hello World
... 4.018 total
```

### I/O-bound Requests

The `/io` path starts a long task, which releases the connection token, so up to `limiter_maximum_long_tasks` requests are processed concurrently:

```console
> time (for i in 1 2 3 4; do curl -s http://localhost:8080/io & done; wait)
Hello World
Hello World
Hello World
Hello World
... 1.322 total
```

Once a connection has started a long task, the response includes `connection: close`. This prevents a subsequent CPU-bound request on the same connection from exceeding the connection limit.
