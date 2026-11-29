# Changelog

## Unreleased

### Added: `Checks::HTTP` upstream check

A new opt-in check, `Rack::Healthcheck::Checks::HTTP`, probes an HTTP upstream from a configured URL or an app-owned request block and reports the observed `http_status` plus a fixed `error_code` on failure in the detailed response. It is added to `config.checks` like any other check. Existing checks, `HTTPRequest`, routes, authentication and the runner are unchanged, and no request is made at boot or by `GET /healthcheck`. See the [README](README.md#http-upstream-check) for options and timeout limits.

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
4. Update any JSON consumers to identify checks by `name` and `type`. The detailed HTTP response no longer includes check URLs, `details`, or custom result fields. The per-check fields that can appear are `name`, `type`, `status`, `optional`, and `time`. Do not put secrets in display labels. The Ruby check objects are unchanged; use private application diagnostics for troubleshooting.

### What monitors should expect

- `404` — Basic Auth is not configured or its configuration is invalid.
- `401` with `WWW-Authenticate` — the endpoint is configured, but credentials are missing or incorrect.
- `400` — Rack rejected a malformed or unsupported authorization request.
- `200` / `503` — authenticated dependency report. A failed required check returns `503`; an optional failure is reported but does not by itself change the status from `200`.
- `500` — a generic response for an unexpected probe or serialization error, without the raw error text. An unhandled timeout from a check also gets this response. A deadline raised in the HTTP request thread still propagates to the host's timeout handler.

The `400`, `401`, and `404` responses do not run any checks. Detailed responses use `Cache-Control: no-store`.

Authenticated detailed checks now emit sanitized warnings to the host's Rack logger or error stream. The warnings use stable categories and one-based check positions when applicable, with no exception details. Logging failures do not replace the HTTP response.

### Compatibility

The gem now declares Rack `~> 3.2` as a runtime dependency (Rack 3.2 or a later 3.x version). Make sure your application can resolve that version before upgrading. See the [README](README.md#enable-detailed-diagnostics) for more deployment guidance.
