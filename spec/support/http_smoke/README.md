# HTTP smoke tests with dummy apps

The apps live in `spec/dummy/{rack,rails,hanami}`; the process and HTTP harness is in
`spec/support/http_smoke`. From a Git checkout, install the root bundle and run the opt-in suite:

```sh
bundle install
bundle exec rspec spec/integration/http_smoke_examples.rb
```

The suite builds and unpacks the checkout's gem and runs Rack, Rails and
Hanami in separate Puma processes. Each host uses its own frozen bundle;
missing dummy-app gems are installed from RubyGems without changing the root
bundle. Puma binds an OS-assigned port on `127.0.0.1` and wraps each app in
`Rack::Lint` except at the Action Cable fixture's full-hijack endpoint. The child verifies that the middleware loaded from the unpacked
gem, not the checkout or an installed copy. The gem is built once per run. Server
processes are stopped after each example and temporary files after the run.

The same HTTP assertions check application traffic, 404 fallthrough, GET
liveness, a Basic Auth challenge for unauthenticated diagnostics, and the
authenticated JSON response from one app-owned, manually configured check.
The fixture credentials are for loopback testing only. No Redis, Valkey, or
other backing service is needed.
The ordinary `bundle exec rspec` run does not boot the fixture apps.

The Rails fixture also exposes a real Action Cable endpoint with the in-process `async` adapter.
The WebSocket probe must receive the Action Cable welcome message; it also exercises a connection
rejected after upgrade, an invalid origin and a non-WebSocket route.
