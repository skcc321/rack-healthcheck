[![Release](https://img.shields.io/github/v/release/skcc321/rack-healthcheck)](https://github.com/skcc321/rack-healthcheck/releases)
[![CI](https://github.com/skcc321/rack-healthcheck/actions/workflows/ci.yml/badge.svg)](https://github.com/skcc321/rack-healthcheck/actions/workflows/ci.yml)
[![Test Coverage](https://codecov.io/gh/skcc321/rack-healthcheck/branch/master/graph/badge.svg)](https://codecov.io/gh/skcc321/rack-healthcheck)
[![Ruby](https://img.shields.io/badge/ruby-%3E%3D%203.4.12-red)](https://www.ruby-lang.org)
[![License](https://img.shields.io/github/license/skcc321/rack-healthcheck)](LICENSE.txt)

# Rack::Healthcheck

Rack middleware that exposes lightweight health endpoints and detailed dependency checks for Rails, Sinatra, and other Rack applications.

## Requirements

- Ruby 3.4.12 or newer.
- Add and load the client gems for the checks you configure. They are not runtime dependencies of `rack-healthcheck`.

A built-in check that raises an error reports `status: false`. Its Ruby check object still exposes its local `details`; the HTTP response does not expose the error text.

## Installation

This README describes `master`, which requires Rack 3.2 or later in the Rack 3 series. Install from GitHub by adding this to your application's `Gemfile`:

```ruby
gem "rack-healthcheck", github: "skcc321/rack-healthcheck", branch: "master"
```

Then install it:

```bash
bundle install
```

Commit `Gemfile.lock` to pin the resolved revision. The tagged release `v0.4.0` predates the Rack 3 response fixes, and the gem on RubyGems.org is not published by this fork.

## Middleware Setup

### Rails

Add the middleware in `config/application.rb`:

```ruby
config.middleware.use Rack::Healthcheck::Middleware
```

If middleware ordering matters in your application, place it explicitly:

```ruby
config.middleware.insert_before 0, Rack::Healthcheck::Middleware
```

### Sinatra and Rack

Add the middleware in `config.ru`:

```ruby
require "rack/healthcheck"

use Rack::Healthcheck::Middleware
```

## Configuration

Configure the application metadata and checks during application initialization:

```ruby
Rack::Healthcheck.configure do |config|
  config.app_name = "My Application"
  config.app_version = "1.0.0"
  config.checks = [
    Rack::Healthcheck::Checks::ActiveRecord.new(
      "Primary database",
      { connected_to: { role: :writing } }
    ),
    Rack::Healthcheck::Checks::Redis.new(
      "Cache",
      { url: "redis://localhost:6379" }
    ),
    Rack::Healthcheck::Checks::HTTPRequest.new(
      "Internal API",
      {
        url: "http://localhost:3001/healthcheck",
        service_type: Rack::Healthcheck::Type::INTERNAL_SERVICE,
        expected_result: "LIVE",
        optional: true
      }
    )
  ]
end
```

`app_name` and `app_version` are included in authenticated detailed responses. `checks` should be an array; when omitted, the detailed endpoint returns an empty `checks` array after authentication.

### Enable detailed diagnostics

`GET /healthcheck/complete` is disabled by default, including at custom mounts. To enable it, explicitly configure a dedicated HTTP Basic Auth credential pair during application initialization:

```ruby
Rack::Healthcheck.configure do |config|
  config.basic_auth = {
    username: ENV["HEALTHCHECK_USERNAME"],
    password: ENV["HEALTHCHECK_PASSWORD"]
  }
end
```

**HTTPS required:** Send Basic Auth credentials only over HTTPS. Basic Auth uses Base64, not encryption ([RFC 7617](https://www.rfc-editor.org/rfc/rfc7617.html)). The middleware does not enforce TLS: configure it at ingress, protect the proxy-to-app hop, and keep the `Authorization` header out of logs. Do not send credentials to an HTTP URL and rely on a redirect.

Alternatively, set `config.basic_auth = { credentials: ENV["HEALTHCHECK_CREDENTIALS"] }` inside the configuration block. This value is a raw `username:password` string, not Base64 or an `Authorization` header. Only the first colon is a separator; passwords can contain colons in either form.

The environment variable names above are examples; the gem does not read them automatically. Inject the credentials from your deployment's secret store. Use exactly one form with the shown symbol keys and no extras. Both values must be non-blank printable ASCII strings, and the username must not contain a colon. Missing or invalid configuration returns `404`; with valid configuration, missing or incorrect credentials return `401` with a Basic challenge, while Rack can return `400` for a malformed or unsupported authorization request. None of these responses starts any checks. The credential pair protects only `/complete` and applies to all mounts in the process.

Rack decodes the credentials. The verifier keeps the configured pair in memory and uses Rack’s timing-safe comparison for both values, without skipping the password check when the username differs. The comparison does not hide differences in credential length. Use a dedicated, high-entropy monitoring password and do not log the configuration or request headers.

**Migration:** Keep unauthenticated liveness monitors on `GET /healthcheck`. For dependency monitoring, provision a strong, unique password, forward the `Authorization` header, restrict access to authorized clients, and verify both rejected and authenticated requests through your ingress.

### Check Options

Every check has a display name. Most checks also accept:

- `optional`: defaults to `false`. An optional check still runs and reports its own result, but its failure does not make `/healthcheck/complete` unhealthy.
- `url`: connection configuration or local metadata, depending on the check. It is not included in the HTTP response.

Common integrations are:

| Check | Client | Configuration |
| --- | --- | --- |
| `ActiveRecord` | `activerecord` | Optional `connection_class` for an existing app pool and `connected_to` hash for a role or shard; optional `url` metadata |
| `Sequel` | `sequel` and a database adapter | Connection `url` or an existing `Sequel::Database` as `client:` |
| `MongoDB` | `mongoid` | Optional Mongoid client `name` (default `:default`); optional `url` metadata |
| `RabbitMQ` | `bunny` | Bunny connection options such as `hosts`, `port`, `user`, and `pass` |
| `Elasticsearch` | `elasticsearch` | Connection `url` or an existing `Elasticsearch::Client` via `client:` |
| `Redis` | `redis` | Redis connection options such as `url`, `password`, and timeouts; or an app-owned `client:` or `pool:` |
| `ActionCable` | `websocket-driver` | Required WebSocket `url`; optional `origin`, `timeout`, and `optional` |
| `HTTPRequest` | Ruby standard library | Required `url`, `service_type`, and `expected_result` string or regular expression |
| `S3` | `aws-sdk-s3` | Required `bucket`; optional `client` (`Aws::S3::Client`); uploads and deletes a probe object |

Valid HTTP request service types are `CACHE`, `EXTERNAL_SERVICE`, `INTERNAL_SERVICE`, `STORAGE`, `MESSAGING`, `DATABASE`, and `FILE`, available as constants under `Rack::Healthcheck::Type`.

#### Reuse an application-owned ActiveRecord pool

The check runs `SELECT 1 + 1` through `ActiveRecord::Base` by default. To monitor another database, pass
the abstract model class that owns its pool. For example, in a Rails app that already declares a `reporting`
database in `config/database.yml`:

```ruby
# app/models/reporting_record.rb
class ReportingRecord < ApplicationRecord
  self.abstract_class = true
  connects_to database: { writing: :reporting }
end

# Add to config.checks after the model is available:
Rack::Healthcheck::Checks::ActiveRecord.new("Reporting database", {
  connection_class: ReportingRecord,
  connected_to: { role: :writing }
})
```

No URL or raw connection is needed. ActiveRecord resolves the pool for the selected class using its normal
inheritance rules. Omit `connected_to` to use the class's current role and shard on the probe worker; pass
`{ role: :reading, shard: :europe }`, for example, only if the class is configured for that role and shard.
For a class configured with just `establish_connection`, omit `connected_to` unless ActiveRecord supports
role switching on that class. The check borrows a connection with `with_connection`; it does not establish,
disconnect, or reconfigure the application pool. Set finite checkout, connection, and query timeouts in the
application: a busy pool can report `timeout` even when the database is reachable. Omit `connection_class`
for the default; explicitly passing `nil` reports `misconfigured`.

For a reloadable Rails model, build the check in `Rails.application.config.to_prepare` and replace its
entry in `config.checks` rather than appending another one on every reload.

#### Reuse an application-owned Redis client (opt-in)

Add one of these checks to `config.checks` using the object your application already uses:

```ruby
Rack::Healthcheck::Checks::Redis.new("Cache", { client: app_redis })
# Or, if the application uses the connection_pool gem:
Rack::Healthcheck::Checks::Redis.new("Cache", { pool: app_redis_pool })
```

`client:` takes a redis-rb `Redis` instance. `pool:` takes a `ConnectionPool` from the
`connection_pool` gem whose entries are redis-rb `Redis` instances. Raw `RedisClient` objects
and pool wrappers are not supported. Either form accepts `optional:`, but cannot be combined
with the other form or with `url:`, `password:`, or other connection options. Without either
option, the check still opens and closes its own client for each run.
An invalid combination is reported as `misconfigured` when the check runs. Unlike the other
`client:` checks, any explicitly present key counts: `client: nil` or `pool: nil` is
`misconfigured`, and so is `url: nil` (or any other connection option) next to `client:`/`pool:`.

All forms run `INFO`, so the Redis user needs permission for that command. Reuse checks an
existing client path, not whether a separate new connection can authenticate. redis-rb handles
lazy connections and reconnects as usual, and the first checkout can invoke the application's
pool factory. The check never closes or reconfigures app-owned clients, and returns a pool lease
even if `INFO` fails.

The check adds no deadline of its own. Use bounded Redis I/O and pool checkout timeouts, and
don't share a client used for blocking commands. `INFO` waits behind other commands on that
client, and a stuck probe can hold up later detailed healthcheck requests. A pool checkout
competes with application work: a full pool can report `timeout` even when Redis itself is healthy.

#### Reuse an application-owned Sequel database

Add this to `config.checks` if the application already holds a `Sequel::Database`:

```ruby
Rack::Healthcheck::Checks::Sequel.new("Database", { client: app_db })
```

Set either `client:` or `url:`; a `nil` value counts as unset. The check runs the same lightweight query
through the application's pool. It follows Sequel's normal routing for reads, including the `:read_only`
server if configured; it does not check every shard.
It does not disconnect or reconfigure the database, and a warm connection does not verify a fresh login.
Use a database and adapter safe to call from another thread with a built-in concurrent Sequel pool
(`threaded`, `sharded_threaded`, `timed_queue`, or `sharded_timed_queue`). Sequel still manages the pool,
including discarding broken connections.
Pool exhaustion reports `timeout` after the application's `pool_timeout`. A required check makes the detailed
endpoint unhealthy in that case; use `optional: true` to report pool saturation without failing the endpoint.
Configure connection and query timeouts on the application's database or adapter (for PostgreSQL, for example,
`connect_timeout` and server-side `statement_timeout`). The check does not impose its own deadline.
Keep using `url:` to probe through an independent connection without using an application pool slot.

#### Use an existing S3 client

```ruby
Rack::Healthcheck::Checks::S3.new("Object storage", bucket: "health-probes", client: app_s3_client)
```

Supply the bucket explicitly. With `client:` the check uses the application's `Aws::S3::Client` as configured;
omitting it (or passing `nil`) keeps the SDK default configuration path. The check never closes or reconfigures
the client. Create it after fork for use from the check's worker threads, with finite I/O and credential refresh
timeouts and bounded retries. The check adds no separate deadline; a stuck probe delays later detailed requests.
Do not pass a client built with `stub_responses: true` or `raise_response_errors: false`: such a client can report
healthy without storing or deleting anything.

In either mode, give the client permission to upload and delete objects under `rack-healthcheck/` in that bucket.
Use a dedicated unversioned probe bucket if possible: a failed delete can leave an object behind, and normal
deletes in a versioned bucket can leave versions or delete markers. The probe does not delete versions.

#### Reuse an application-owned Elasticsearch client (opt-in)

To check Elasticsearch using the same client as the application, add this check to `config.checks`:

```ruby
Rack::Healthcheck::Checks::Elasticsearch.new("Search", client: app_elasticsearch_client)
```

Pass a configured `Elasticsearch::Client`, without `url:` or `options:`. Without `client:` (or with `client: nil`), the existing URL-based check is unchanged. Both modes call `client.cluster.health`; a successful API response counts as up even if the response reports a red cluster. This is not a check of every node or a fresh connection or login test.

An invalid `client:` or a conflicting setting reports `misconfigured` when the check runs. Recognized transport failures use the existing codes; a custom transport may raise errors the check does not recognize. HTTP rejections, including 401 and 403, do not publish a code.

The application owns the supplied client and its transport. Rack Healthcheck does not close, restart, or reconfigure it. Use a client and transport suitable for the check worker threads, create it in the serving process after any fork, and configure finite connection and I/O timeouts and bounded retries in the application. There is no extra probe deadline for a borrowed client. A stuck call blocks later detailed requests in the same process and can tie up server threads. The detailed report omits the client's settings, response body and raw errors; the client's own logging is controlled by the application.

#### Action Cable WebSocket check

Opt in by making `websocket-driver` available in the monitoring process (tested with `0.9.2`;
Rails Action Cable already depends on it) and adding this check to `config.checks`:

```ruby
Rack::Healthcheck::Checks::ActionCable.new("Action Cable", {
  url: "wss://cable.example.com/cable",
  origin: "https://app.example.com",
  timeout: 2
})
```

The check opens a direct WebSocket connection and requires both negotiation of `actioncable-v1-json`
and the Action Cable `welcome` message. A plain HTTP 200 or an upgrade followed by a rejected
connection is not healthy. Supply an origin the server already allows; do not disable origin checks.
The probe sends no cookies, credentials, subscription commands or broadcasts. If your connection
requires authentication, use this check only against an endpoint that intentionally accepts this
probe; do not weaken authentication on your existing endpoint. Use a trusted, deployment-configured
URL with no secrets. Redirects and HTTP proxies are not followed; `wss` verifies the peer with the
process's OpenSSL trust settings. The timeout is in seconds (default: 5) for the probe's connection
and WebSocket exchange, not for the whole healthcheck request. If you monitor a Cable endpoint
served by the same process, leave a server thread available to handle the probe connection.

This tests **WebSocket connection readiness from the monitoring process**, not **pub/sub adapter
readiness**. It does not test channel subscriptions, message delivery, broker availability, or
cross-process delivery, and does not require Redis. See the [Action Cable guide](https://guides.rubyonrails.org/action_cable_overview.html).

### Karafka broker metadata (opt-in)

In a Rack process where your application already loads and configures Karafka, require the check explicitly and add it to `config.checks`:

```ruby
require "rack/healthcheck/checks/karafka"

karafka_check = Rack::Healthcheck::Checks::Karafka.new("Kafka broker metadata", optional: true) do
  ::Karafka::Admin.new
end
# Add karafka_check to your existing config.checks array.
```

The block runs only on authenticated detailed requests. Return a configured `Karafka::Admin` instance; `Admin.new` uses the app's settings for its primary cluster, or you can pass `kafka:` for a different cluster. Rack Healthcheck neither installs nor boots Karafka and does not manage the supplied admin's lifecycle. Omit `optional: true` if the check should affect the aggregate detailed result.

The check calls [`Karafka::Admin#cluster_info`](https://karafka.io/docs/code/karafka/Karafka/Admin.html#cluster_info-instance_method) and requires a nonempty broker list. This is a read-only metadata request: it does not publish messages, subscribe or join a consumer group, or commit offsets. A successful response is **not** proof that every broker, topic or partition works, that producer/consumer permissions are present, or that a Karafka process is running, polling or ready. For process probes, use [Karafka's Kubernetes deployment guidance](https://karafka.io/docs/Infrastructure-Deployment/#kubernetes) for your deployed version and mode.

Cluster-wide metadata requests can be expensive on large clusters. Karafka and its driver control retries and timeouts; Rack Healthcheck adds no separate deadline. Failure reports contain the failed check status, not metadata, driver error text or an `error_code`. Configure the application's driver logs separately; those logs are outside the HTTP report.

### SMTP handshake (opt-in)

Add `gem "net-smtp", "0.5.2"` (the tested version) to your application's Gemfile:

```ruby
require "rack/healthcheck/checks/smtp"

Rack::Healthcheck.configure do |config|
  smtp = Rack::Healthcheck::Checks::Smtp.new("smtp", {
    host: "smtp.example.net", port: 587, transport: :starttls,
    helo: "app.example.net", optional: true
  })
  config.checks += [smtp]
end
```

Set `host`, `port`, and `transport` explicitly. `:starttls` requires the TLS upgrade, `:tls` starts
with TLS, and `:plain` deliberately uses cleartext without upgrading. Both TLS modes verify the
server certificate and hostname with the Ruby/OpenSSL trust configuration. `helo` is optional and
defaults to `localhost`.

The check uses a fresh `Net::SMTP` session and closes it with `QUIT`. Success means that the client
accepted the greeting and `EHLO` (or its native `HELO` fallback), negotiated TLS when configured, and
completed `QUIT`. It is not a strict validator of SMTP reply framing. The check never authenticates,
looks up mailboxes, submits a message, or touches the application's mail client. A healthy check does
not establish that the app can authenticate, that the relay will accept mail, or that delivery works.

The client uses five-second open and per-read timeouts, with a ten-second session deadline including
`QUIT`. This does not impose a reply-size limit; probe only trusted, operator-configured endpoints.
Invalid check options and a missing `net-smtp` report `misconfigured`; a refused connection reports
`connection_error`; a read or session timeout with `transport: :plain` reports `timeout`. Other
failures are unhealthy without a public code or raw error/reply text. This is separate from the
Mailgunner HTTP check.

## Endpoints

The default mount path exposes two exact routes:

| Route | Methods | Response |
| --- | --- | --- |
| `/healthcheck` | `GET`, `POST`, `DELETE` | HTTP 200 with plain-text `LIVE` or `DEAD` |
| `/healthcheck/complete` | `GET` | HTTP 404 when disabled, 401 with a Basic challenge for missing or incorrect credentials, 400 for an invalid auth request rejected by Rack, or authenticated JSON (200 if all required checks pass, 503 otherwise) |

`GET /healthcheck` returns the current load-balancer state without running dependency checks. `POST` changes the state to `LIVE`, and `DELETE` changes it to `DEAD`. The state is kept in memory per process, so with a multi-process server (Puma cluster, Unicorn) `POST` and `DELETE` only affect the worker that handled the request. These routes are not authenticated; restrict them at the proxy or network level.

`GET /healthcheck/complete` does not run probes until authentication succeeds. Authenticated requests run configured checks concurrently and return application metadata and each result. Detailed requests in the same process run one at a time, even across mounts, so one request cannot overwrite another's check results. If a detailed request is interrupted, the next one still waits for its running checks to finish. The lightweight `/healthcheck` route does not wait for detailed requests. Detailed responses include `Cache-Control: no-store`; an unexpected probe or serialization error returns a generic HTTP 500.

Example response:

```json
{
  "name": "My Application",
  "status": true,
  "version": "1.0.0",
  "checks": [
    {
      "name": "Primary database",
      "type": "DATABASE",
      "status": true,
      "optional": false,
      "time": 0.012
    },
    {
      "name": "Internal API",
      "type": "INTERNAL_SERVICE",
      "status": false,
      "optional": true,
      "time": 0.045
    }
  ]
}
```

This response is HTTP 200: the database is healthy, and the failed API check is optional. The HTTP response omits `url`, `details`, and nonstandard check result fields. Treat app metadata and check names/types as display labels; do not put secrets, connection strings, or probe output in them. Consumers that used `url` or `details` must switch to status and use private application diagnostics for troubleshooting.

For `Checks::HTTPRequest`, the authenticated report can also include an integer `http_status` from the upstream response after any redirects. This is independent of the check's Boolean `status` and the endpoint's HTTP 200/503: an upstream 200 can still fail the configured body match. If the probe times out or the connection fails before a final response is available, the report instead includes `error_code: "timeout"` or `error_code: "connection_error"`. Any check can report an `error_code` when its failure is a recognised Ruby timeout or network error (`"timeout"`, `"connection_error"`) or a missing library or adapter (`"misconfigured"`). `Checks::HTTPRequest` reports a transport failure that is not a timeout, including DNS and TLS, as `"connection_error"`; no code reveals whether credentials were rejected. Other failures may have neither field. Upstream headers, bodies and raw exception messages are never included. A custom check can offer these two fields by defining `#public_diagnostics`, a Hash with Symbol keys (`:http_status`, `:error_code`) and, for the code, the Symbols `:timeout`, `:connection_error` or `:misconfigured`; the report publishes only a valid `http_status` (an integer from 100 to 599) or an `error_code` from that set, never both, and drops everything else. A check subclass can describe what its own client's exceptions mean by overriding the private `error_code_for(error)` and calling the private `classify_error(error, timeout: [...], connection_error: [...], misconfigured: [...], withhold: [...])` helper, which inspects the exception classes and the `cause` chain, never the message.

On authenticated detailed requests, rack-healthcheck sends best-effort warnings to the host's `rack.logger`, or to `rack.errors` if no logger is provided. Keep these logs private. Warnings contain a stable category (`check_failed`, `worker_error`, `worker_timeout`, or `report_error`). For check failures, `check=1` denotes the first entry in `config.checks`, not its display name. Report-generation failures have no check identifier. Warnings do not include exception text, check names, connection strings, or request headers, and are not included in the HTTP response.

The sink is called from a separate thread after check workers have drained. The request waits up to 100 ms for the writer and remains subject to host deadlines. A writer can outlive its request. Warnings are skipped while a writer is busy, even during normal concurrent requests or across mounts; an interrupted request can also skip reporting entirely. Use a thread-safe sink that remains usable after the response, with its own I/O timeouts. The gem cannot control logging done independently by the host or its sink.

Unknown routes and unsupported methods are passed to the wrapped Rack application.

### Custom Mount Path

Pass a base path to the middleware to change both routes:

```ruby
# Rails
config.middleware.use Rack::Healthcheck::Middleware, "/status"

# Sinatra or Rack
use Rack::Healthcheck::Middleware, "/status"
```

This exposes `/status` and `/status/complete` on this middleware instance without changing the routes of other instances. The load-balancer state and check configuration are still shared within the process.

## Development

Install dependencies and run the checks locally:

```bash
bin/setup
bundle exec rspec
bundle exec rubocop -D
bundle exec rake build
```

The Redis, RabbitMQ, MongoDB, PostgreSQL, Elasticsearch and S3 check specs run against disposable real servers. CI starts them from `spec/compose.yaml`; locally they are skipped unless you configure those fixtures:

```bash
docker compose -f spec/compose.yaml up --detach --wait redis rabbitmq mongo postgres elasticsearch minio
export REDIS_TEST_URL=redis://127.0.0.1:6379 REDIS_TEST_PASSWORD=healthcheck-dev
export RABBITMQ_TEST_USER=healthcheck RABBITMQ_TEST_PASSWORD=healthcheck-dev
export MONGO_TEST_USER=healthcheck MONGO_TEST_PASSWORD=healthcheck-dev
export POSTGRES_TEST_USER=healthcheck POSTGRES_TEST_PASSWORD=healthcheck-dev
export ELASTICSEARCH_TEST_URL=http://127.0.0.1:9200
export S3_TEST_ENDPOINT=http://127.0.0.1:9000 S3_TEST_ACCESS_KEY=healthcheck S3_TEST_SECRET_KEY=healthcheck-dev
export S3_TEST_BUCKET=healthcheck-test
bundle exec rspec
docker compose -f spec/compose.yaml down --volumes
```

Use disposable services: the Redis examples use `CLIENT PAUSE` and `ACL SETUSER`, and the PostgreSQL examples create and drop roles and databases and terminate a test session. Set `REDIS_TEST_PORT`, `RABBITMQ_TEST_PORT`, `MONGO_TEST_PORT` or `POSTGRES_TEST_PORT` if a port is taken, and use the same port in `REDIS_TEST_URL` (the other specs read their port from the corresponding variable).

The Elasticsearch fixture has no authentication and is published on loopback only. If port 9200 is taken, set `ELASTICSEARCH_TEST_PORT` before starting Compose and use the same port in `ELASTICSEARCH_TEST_URL`.

The MinIO fixture uses a disposable root login and bucket. If port 9000 is taken, set `S3_TEST_PORT` before starting Compose and use the same port in `S3_TEST_ENDPOINT`. For custom credentials or a custom bucket, set the same `S3_TEST_*` variables before starting Compose and running the specs.

The Karafka integration examples are opt-in and use a separate bundle (Karafka 2.6.1 and `karafka-rdkafka` 0.32.3). Start a disposable Kafka broker (tested with Apache Kafka 4.1.2), and point the suite at its bootstrap listener:

```bash
BUNDLE_GEMFILE=spec/dummy/karafka/Gemfile bundle install
KARAFKA_TEST_BOOTSTRAP=127.0.0.1:19092 BUNDLE_GEMFILE=spec/dummy/karafka/Gemfile \
  bundle exec rspec --options /dev/null -I lib spec/integration/karafka_examples.rb
```

RSpec generates an HTML coverage report at `coverage/index.html`. GitHub Actions also uploads that directory as the `coverage-report` artifact and sends the machine-readable report to Codecov.

## Acknowledgements

Rack::Healthcheck was originally created by [Leandro Maduro](https://github.com/leandro-maduro) in the [original repository](https://github.com/leandro-maduro/rack-healthcheck). This repository continues that work and retains the original author's copyright notice in the MIT license.

## Contributing

1. [Fork the repository](https://github.com/skcc321/rack-healthcheck/fork).
2. Create a feature branch.
3. Add tests for behavioral changes.
4. Run RSpec and RuboCop.
5. Open a pull request.

## License

The gem is available as open source under the terms of the [MIT License](LICENSE.txt).
