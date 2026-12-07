Stable Link verification investigation

The reported generic verification failure is not enough to identify an origin
routing defect. The native checker previously returned the same error for an
HTTP failure, an oversized response, an unexpected response URL and a wrong
proof body. The helper also discarded remote route application results. These
are demonstrated diagnostic gaps, rather than evidence for a specific live
Cloudflare configuration change.

Instant Link supplies the origin URL, TLS server name and CA file on the command
line. Stable Link runs with its saved connector token and receives ingress rules
from Cloudflare. Provisioning sends the pinned loopback HTTPS endpoint, TLS
server name and persistent CA file under each rule's originRequest. Start checks
that the prepared endpoint matches the saved reservation. DNS publication is
checked before preparing the Stable generation. Both paths stage a challenge,
verify the exact response, commit, and verify discovery before publishing URLs.

Controlled coverage

- StableSetupLifecycleTests now uses the native proof and discovery checker with
  URLProtocol responses through provision and normal Start. It previously
  replaced both checks with successful no-ops.
- A valid proof reaches Online. A 503 or a 200 with the wrong body stays Off,
  does not commit, and records distinct sanitized failure categories.
- Retry and Stop/Start retain the serialized reservation and connector token;
  a fresh session reloads the same reservation. Stop returns Off.
- CloudflaredConnectorTests exercises remote configuration applied/rejected
  events without requiring an Instant Link announcement.

The fixture simulates IPC, cloudflared and HTTP transport; it does not establish
an actual TLS tunnel, query public DNS or prove the affected live route works.
App relaunch coverage reloads the reservation; it does not restart a real core.

Evidence still needed

Obtain the sanitized stable-sharing-failed line from manager.log after an
explicitly authorized affected Stable Link attempt. It records only a fixed
failure category (including HTTP status), process liveness, whether a registration
was observed and the last route application category. Raw connector messages,
configuration, hostnames, file paths, challenge/proof strings, bodies and tokens
are not recorded. Registration is historical observation, not current tunnel
health. Unknown route status means no recognized event was observed.

A registered connector with a rejected route suggests configuration/origin setup;
a running process alone is not proof of registration. An applied route and HTTP
502 suggests origin reachability/TLS investigation; HTTP 403 can require edge
policy investigation. These are investigation branches, not proven diagnoses.
A 200 with wrong bytes remains distinct from those HTTP errors. Do not remove
verification, regenerate the hostname, or change live Cloudflare settings based
on the generic error alone.

References

- https://developers.cloudflare.com/tunnel/reference/origin-parameters/
- https://developers.cloudflare.com/api/resources/zero_trust/subresources/tunnels/subresources/cloudflared/subresources/configurations/methods/update/
- https://github.com/cloudflare/cloudflared/blob/master/orchestration/orchestrator.go

Validation

`swift test`: 101 tests executed, 4 skipped, zero failures. Three packaged-runtime
checks lacked their optional asset environment variables; a keyboard focus test
skipped because its fixture window could not activate. The Stable Link lifecycle,
native proof/discovery and connector diagnostics tests passed.
`python3 scripts/test-release-tools.py`: 6 tests passed. `git diff --check` passed.
Live tunnel behavior and a real core/app restart remain unverified.
