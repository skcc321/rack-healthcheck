# Changelog

## Unreleased

### Added: opt-in SMTP handshake

`Checks::Smtp` opens a fresh unauthenticated SMTP session using `net-smtp` and closes it without
submitting mail. It supports explicit cleartext, required STARTTLS, and implicit TLS. It checks
SMTP handshake reachability, not authentication, mailbox availability, or delivery.

### Added: opt-in ActiveRecord pool selection

`Checks::ActiveRecord` accepts `connection_class:` for an application's abstract model class with an existing
pool. `connected_to:` scopes to that class when supplied. The default `ActiveRecord::Base` probe, SQL, and
public diagnostic format are unchanged; no additional URL or runtime dependency is required.

### Added: opt-in Redis client reuse

`Checks::Redis` can run `INFO` through an application-owned redis-rb client (`client:`) or a
`ConnectionPool` of redis-rb clients (`pool:`). The existing connection options remain supported;
the check closes only clients it creates.

### Added: reuse an application-owned Sequel database

`Checks::Sequel` accepts `client:` instead of `url:` to run its existing query through the application's
Sequel pool. A pool checkout timeout is reported as `timeout`. The check does not disconnect the database,
and the existing `url:` path is unchanged.

### Added: opt-in Action Cable WebSocket check

`Checks::ActionCable` requires a valid WebSocket upgrade and an Action Cable `welcome` message
from an explicitly configured endpoint. It does not check pub/sub readiness or send broadcasts.
No new mandatory runtime dependencies; the check uses `websocket-driver` when configured.

### Added: opt-in Karafka broker metadata check

`Checks::Karafka` uses an explicitly supplied Karafka admin resolver to read broker metadata without publishing, joining consumer groups, or committing offsets. It checks metadata reachability, not Karafka process liveness or consumer readiness. Failures publish no `error_code`, and there is no new runtime dependency.

### Added: opt-in Elasticsearch client reuse

`Checks::Elasticsearch` accepts `client:` for an application-owned `Elasticsearch::Client`. The probe still calls `cluster.health`, using the supplied client's transport settings without taking ownership. Use `client:` instead of `url:` or `options:`; existing URL checks and safe diagnostics are unchanged. No new runtime dependency.

### Fixed: S3 checks report as storage and use independent probes

`Checks::S3` reports type `"STORAGE"` instead of `"DATABASE"`; update any monitors that filter the S3 result by type. Each run uploads and deletes its own object under `rack-healthcheck/` instead of sharing `rack-healthcheck/test.txt`, so bucket policies must allow writes and deletes under that prefix. The local temporary file is removed even if the upload fails. Required/optional behavior and the safe `error_code` mapping are unchanged.

### Added: opt-in reuse of an S3 client

`Checks::S3` accepts an application-owned `Aws::S3::Client` via `client:`. The bucket is still required and the upload/delete probe is unchanged. If `client:` is omitted or `nil`, the check uses the SDK's default configuration as before. Any other non-client value is reported as `misconfigured`.

### Fixed: the MongoDB check works without a client name

`Checks::MongoDB` without `:name` (as documented) used to call `Mongoid.client(nil)`, which raised and made the check report unhealthy even with a healthy server. It now uses Mongoid's `:default` client. A check that was always red because of this may turn green; one with an explicit `name:` is unchanged.

### Fixed: the RabbitMQ check fails when the broker refuses the virtual host

With `automatically_recover: false`, Bunny does not raise when the broker refuses the virtual host (it does not exist, or the user may not use it): `start` returns with the connection closed, and `Checks::RabbitMQ` reported that as healthy. It now reports it as failed, without an error code. (With Bunny's default `automatically_recover: true` Bunny raises and the check already failed.) A connection lost right after `start` is reported the same way. A required check with such a configuration that was green because of this will turn red.

### Security: detailed health checks are now private by default

`GET /healthcheck/complete` (or `/complete` under a custom mount) is disabled unless you configure HTTP Basic Auth. Existing monitors that call it anonymously must migrate. The lightweight `GET /healthcheck` stays unauthenticated and does not run dependency checks. Its behavior and the existing check configuration are unchanged.

### Upgrade your monitors

1. Keep liveness monitors on `GET /healthcheck`. If you do not need dependency monitoring, leave the detailed endpoint disabled.
2. If you need dependency monitoring, configure a dedicated credential pair in your application initializer:

   ```ruby
   Rack::Healthcheck.configure do |config|
     config.basic_auth = {
       username: ENV["HEALTHCHECK_USERNAME"],
       password: ENV["HEALTHCHECK_PASSWORD"]
     }
   end
   ```

   Alternatively, set `config.basic_auth = { credentials: ENV["HEALTHCHECK_CREDENTIALS"] }` in the same block. That value is a raw `username:password` string, not Base64. Use one form only. Both values must be non-blank printable ASCII; the username cannot contain a colon, but the password can. The gem does not read these variables automatically. The same configuration applies to all mounts in the process.
3. **HTTPS required.** Send Basic Auth credentials directly to an HTTPS URL; do not rely on an HTTP redirect. Use a unique, high-entropy password from your secret store. The middleware does not enforce TLS: configure it at ingress, protect the hop to the app, forward `Authorization`, and keep it out of logs. Restrict the detailed endpoint to monitoring clients.
4. Update any JSON consumers to identify checks by `name` and `type`. The detailed HTTP response no longer includes check URLs, `details`, or custom result fields. The common per-check fields are `name`, `type`, `status`, `optional`, and `time`. Do not put secrets in display labels. Existing Ruby check methods are unchanged; `Checks::Base` gains one additive method, `#public_diagnostics` (empty by default). Use private application diagnostics for troubleshooting.

### What monitors should expect

- `404` — Basic Auth is not configured or its configuration is invalid.
- `401` with `WWW-Authenticate` — the endpoint is configured, but credentials are missing or incorrect.
- `400` — Rack rejected a malformed or unsupported authorization request.
- `200` / `503` — authenticated dependency report. A failed required check returns `503`; an optional failure is reported but does not by itself change the status from `200`.
- `500` — a generic response for an unexpected probe or serialization error, without the raw error text. An unhandled timeout from a check also gets this response. A deadline raised in the HTTP request thread still propagates to the host's timeout handler.

The `400`, `401`, and `404` responses do not run any checks. Detailed responses use `Cache-Control: no-store`.

Authenticated detailed checks now emit sanitized warnings to the host's Rack logger or error stream. The warnings use stable categories and one-based check positions when applicable, with no exception details. Logging failures do not replace the HTTP response.

`Checks::HTTPRequest` adds optional, sanitized fields to the authenticated report: integer `http_status` for the final upstream response, or `error_code` for a failure without a final response. Every check can now report an `error_code` when its failure is a recognised Ruby network error or a missing library. The codes are a closed set: `"timeout"`, `"connection_error"` (`Checks::HTTPRequest` also reports DNS and TLS failures this way; they are never reported separately) and `"misconfigured"` (a missing library or adapter). Unrecognised failures report no code. No configuration change is needed. Body matching, redirects, and required/optional health decisions are unchanged.

A check whose library or database adapter cannot be loaded (`LoadError`) is now reported as failed instead of raising out of the middleware. If you wrote a custom check that stored its own `@error_code`, note that `Checks::Base#check` now resets and sets that variable; override the private `error_code_for(error)` instead. It can pass `withhold:` classes (for example a client's authentication failure) to `classify_error`: if one appears anywhere in the failure's cause chain, no code is published, even when the client wrapped it in a connection error.

`Checks::Redis` now reports `error_code` when it fails (redis-rb 5 or newer): `"timeout"` (connecting or reading timed out), `"connection_error"` (refused, unreachable, DNS or TLS failure, dropped connection) and `"misconfigured"` (a URL or option rejected when the client is built, or the `redis` gem is not loaded). A rejected password reports no code, although redis-rb itself raises it as a connection error; so do a missing permission and the server's NOAUTH reply. The required/optional decision is unchanged.

`Checks::RabbitMQ` now reports `error_code` when it fails: `"timeout"` (the connection attempt timed out), `"connection_error"` (refused, unreachable, DNS or TLS failure, a server that accepts the connection but never answers, or one that does not speak AMQP; Bunny does not tell a stalled server apart, so it is not reported as a timeout) and `"misconfigured"` (an option rejected by Bunny, a TLS certificate or key that cannot be read, or the `bunny` gem cannot be loaded). A rejected login (unknown user or wrong password) reports no code, including when an earlier host in a multi-host list refused the connection. Tested with Bunny 3.6. The check now requires `bunny` itself, so an application that did not load Bunny first no longer fails with a `NameError`. The required/optional decision is unchanged.

`Checks::MongoDB` now reports `error_code` when it fails: `"timeout"` (a socket or pool timeout after the connection was made), `"connection_error"` (refused, unreachable, DNS failure including a `mongodb+srv://` name that does not resolve, a server that never answers or does not speak MongoDB; the driver reports all of these as one error without a cause, so none of them is reported as a timeout) and `"misconfigured"` (an invalid connection string or driver option, an unknown authentication mechanism, a missing Mongoid client configuration, or the `mongoid` gem cannot be loaded). A rejected login (unknown user or wrong password) reports no code. Tested with mongo 2.26 and Mongoid 9.1. The check now requires `mongoid` itself, so an application that did not load Mongoid first no longer fails with a `NameError`.

`Checks::Pusher` now reports `error_code` when it fails: `"timeout"` (connecting, sending or reading timed out), `"connection_error"` (refused, unreachable, DNS or TLS failure, dropped connection) and `"misconfigured"` (a missing `app_id`, `key` or `secret`, a malformed `cluster`, or the `pusher` gem cannot be loaded). A rejected key or signature (HTTP 401) reports no code, and neither does any other HTTP error from the Pusher API (400, 403, 404, 5xx). Tested with pusher 2.1.1 and httpclient 2.11.0. The check now requires `pusher` itself, so an application that did not load the gem first no longer fails with a `NameError`.

`Checks::Twilio` now reports `error_code` when it fails: `"timeout"` (the request or connection did not complete in time), `"connection_error"` (refused, reset, unreachable, DNS failure, TLS failure, or a server that does not speak HTTP) and `"misconfigured"` (the `twilio-ruby` gem cannot be loaded, or the account SID cannot be used in the request URL). Any HTTP answer from the API other than success, including a rejected login (401) and a missing permission (403), reports no code; so does a proxy that refuses the connection (407, 403), which twilio-ruby reports as a connection failure. A missing account SID or token is not detected as a misconfiguration: twilio-ruby falls back to its global configuration and the API answers with 401. Tested with twilio-ruby 7.13 and Faraday 2.15, against local sockets and the exception chains the gem raises. The check now requires `twilio-ruby` itself, so an application that did not load it first no longer fails with a `NameError`.

`Checks::Geocoder` now fails when a lookup cannot be reached or rejects the request. Previously Geocoder logged such failures and returned an empty result, so the check stayed green during an outage. The probe bypasses Geocoder's cache and never changes `Geocoder.configure` globally. Existing configuration is unchanged; `lookup:` may now also be an array of lookups or omitted (Geocoder's default lookup), and an optional `ip_lookup:` probes IP lookups. Each probe makes one real API request per lookup, which counts against vendor quotas.

`Checks::Geocoder` also reports `error_code` when it fails: `"timeout"` (the request timed out), `"connection_error"` (refused, unreachable, DNS or TLS failure, or the service answered 5xx) and `"misconfigured"` (an unknown lookup name or other Geocoder configuration error, or the `geocoder` gem cannot be loaded). A rejected API key or a denied request (401/403) reports no code, as do a quota response (429) and an answer Geocoder cannot parse; with several failing lookups no code is reported if any one of the failures is one of these. The probe sends exactly one request per lookup (Net::HTTP's automatic retry is switched off for it). Failures a vendor reports inside a 200 response are not detected. The check now requires `geocoder` itself, so an application that did not load Geocoder first no longer fails with a `NameError`. Tested with Geocoder 1.8.

`Checks::ActiveRecord` now reports `error_code` when it fails: `"timeout"` (the pool could not hand out a connection in time, or a statement, lock wait or SQLite busy timeout), `"connection_error"` (ActiveRecord raised `ConnectionFailed` for a MySQL connection lost while a query ran, or a network error such as a reset connection is the root cause) and `"misconfigured"` (an unknown or unspecified adapter, no connection pool for the configured `connected_to` role or shard, a MySQL or SQLite database that does not exist, or the `active_record` gem cannot be loaded). A cancelled statement (`QueryCanceled`) reports `"timeout"`, whether a statement timeout or an administrator cancelled it. These report no code: ambiguous connection failures from PostgreSQL and mysql2 (ActiveRecord raises one `DatabaseConnectionError` for both a rejected login and an unreachable host, mysql2 reports access denied with the same error class as a connection failure, and PostgreSQL's `PG::ConnectionBad` covers a refused connection, a dropped session, a rejected password and an unknown database, so they cannot be told apart without reading messages), and permission failures, including a SQLite file or directory that cannot be opened (`SQLite3::CantOpenException`, `EACCES`, `EPERM`). Tested against ActiveRecord 8.1 with PostgreSQL and SQLite3; the MySQL behaviour is derived from the `mysql2` adapter code and covered by fixtures. The `pg`, `mysql2` and `sqlite3` gems stay optional. The check now requires `active_record` itself.

`Checks::Marinetraffic` now reports `error_code` for transport timeouts (`"timeout"`) and recognized network or TLS failures (`"connection_error"`). HTTP status errors (including a rejected API key or denied access), proxy CONNECT rejections, malformed HTTP responses and local permission errors, as well as an invalid URL or too many redirects, do not produce a code. A connection that breaks or stalls before the response is complete is reported as a transport failure, because `Net::HTTP` does not record the status in that case. The probe still checks HTTP success, not errors embedded in a successful response body; configuration and required/optional behavior are unchanged.

`Checks::Mailgunner` now reports `error_code` when it fails: `"timeout"` (connecting or reading timed out), `"connection_error"` (refused, unreachable, DNS or TLS failure, dropped connection) and `"misconfigured"` (no API key: neither `api_key` nor `MAILGUN_API_KEY` is set, or the `mailgunner` gem cannot be loaded). A rejected API key (HTTP 401), a missing permission (403) and every other HTTP answer from the Mailgun API, including a proxy that refuses the connection, report no code. Tested with mailgunner 4.0.0 against local sockets and servers. The check now requires `mailgunner` itself, so an application that did not load the gem first no longer fails with a `NameError`.

`Checks::OneSignal` now reports `error_code` when it fails: `"timeout"` (connecting to the API timed out), `"connection_error"` (a refused, unreachable or unresolvable host) and `"misconfigured"` (the `one_signal` gem cannot be loaded, or the app ID cannot be put in the request URI). It reports no code for any HTTP answer other than 200, including a rejected key (401) and a missing permission (403); for a failure that can follow an answer's status line (a read timeout, a reset, a truncated or malformed response); for a proxy that refuses the connection; and for TLS errors other than a connect timeout. Known limit: `Net::HTTP` retries a `GET` once after a connection that broke mid-response, and an error raised by that retry does not link back to the first failure, so the retry's own failure decides the code (for example a server that cuts off its own 403 and then refuses connections is reported as `"connection_error"`). The check now requires `one_signal` itself when `OneSignal::App` is not defined, so an application that did not load it first no longer fails with a `NameError`. Tested with `one_signal` 1.2.2 (the same API as 1.2.0) against loopback sockets; the gem is added to the test group only and the check's configuration and `OneSignal::App.get(id:)` call are unchanged.

### Removed

**Breaking:** `Rack::Healthcheck::Checks::OhPipe` is removed, so code that references it fails to load (`NameError`, or `LoadError` for `require "rack/healthcheck/checks/oh_pipe"`). It only ran Redis `INFO` through the `redis` gem, like `Checks::Redis`, for an internal client that is not published as a gem. If you used it, switch to `Rack::Healthcheck::Checks::Redis` with the same configuration hash, minus keys that are not Redis options (such as `queue_name`, which redis-rb 5 rejects). `optional` works the same. The check reports the type `CACHE` instead of `MESSAGING`, so update dashboards or alerts that filter by type.

`Checks::Sequel` now reports `error_code` for pool timeouts or cancelled PostgreSQL statements (`"timeout"`), identifiable disconnects (`"connection_error"`), and missing or malformed connection settings or an unavailable gem or adapter (`"misconfigured"`). The check loads Sequel on demand. PostgreSQL login and permission failures have no code. A refused connection, DNS failure, missing database, or even a terminated session may also have no code: the `pg` driver can report all of them as `PG::ConnectionBad` with no structured cause or SQLSTATE to distinguish them from rejected logins. The check does not parse error messages or make a second connection to classify the failure. The required/optional decision is unchanged.

`Checks::Elasticsearch` now reports `error_code` when it fails: `"timeout"` (connecting to the server or waiting for its answer timed out), `"connection_error"` (refused, no route, DNS or TLS failure, or a server that does not speak HTTP) and `"misconfigured"` (a URL or option the client rejects, or the `elasticsearch` gem cannot be loaded). A rejected login or missing permission (401/403) reports no code, and neither do other HTTP errors (e.g. 404 or 5xx), HTTP proxy tunnel rejections, or a server that is not Elasticsearch. Tested with elasticsearch 9.5. The check now requires `elasticsearch` itself, so an application that did not load it first no longer fails with a `NameError`.

`Checks::S3` now reports `error_code`: `"timeout"` for a socket timeout, `"connection_error"` for a transport failure (including DNS/TLS or a server that does not speak HTTP), and `"misconfigured"` for a missing or blank bucket option, a typed `NoSuchBucket` (404) or `InvalidBucketName` (400) response from S3, SDK-rejected regions, an invalid HTTP(S) endpoint in `Aws.config`, or a missing `aws-sdk-s3` gem. An HTTP status by itself does not produce a code. Missing or rejected credentials, permission failures, throttling, other S3 service responses, HTTP proxy tunnel rejections and truncated responses that the SDK cannot identify publish no code. The check loads `aws-sdk-s3` on demand; the upload/delete probe and required/optional behavior are unchanged.

`Checks::Flightaware` now reports `error_code`: `"timeout"` for a transport timeout, `"connection_error"` for a network, DNS or TLS failure or a dropped connection, and `"misconfigured"` when the application has not loaded the optional FlightXML2 driver. HTTP responses such as a rejected API key, denied permission, quota errors, HTTP 408 or 5xx, proxy CONNECT rejections, and a peer that does not answer with valid HTTP do not publish a code. The check does not auto-load the driver, whose legacy `AirportInfo` request defaults to plain HTTP. FlightAware ended support for FlightXML2; this change is not a migration to AeroAPI v4.

### Compatibility

The gem now declares Rack `~> 3.2` as a runtime dependency (Rack 3.2 or a later 3.x version). Make sure your application can resolve that version before upgrading. See the [README](README.md#enable-detailed-diagnostics) for more deployment guidance.
