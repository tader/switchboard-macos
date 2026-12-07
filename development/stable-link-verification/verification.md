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
- A valid proof reaches Online. A proof 503 or a 200 with the wrong body stays
  Off, does not commit, and records distinct sanitized failure categories.
- A discovery 503 occurs after commit, revokes that generation, and returns Off.
  Fixed startup/proof/commit/discovery phase labels distinguish the request stage.
- An unexpected helper exit during Start records one failure snapshot before
  teardown invalidates the attempt. User Stop during Start records no failure.
- Retry and Stop/Start retain the serialized reservation and connector token.
  After Stop and a clean policy exit, a fresh manager/session loads the same
  reservation and fixture credential and reaches Online without provisioning.
  Stop returns Off.
- CloudflaredConnectorTests exercises remote configuration applied/rejected
  events without requiring an Instant Link announcement.

The fixture simulates IPC, cloudflared and HTTP transport; it does not establish
an actual TLS tunnel, query public DNS or prove the affected live route works.
Restart coverage creates a new manager/session against saved state with simulated
core IPC; it does not relaunch the actual app or restart a real core.

Evidence still needed

Obtain the sanitized stable-sharing-failed line from manager.log after an
explicitly authorized affected Stable Link attempt. It records only a fixed
verification phase and failure category (including HTTP status), process liveness,
whether a registration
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
- https://github.com/cloudflare/cloudflared/blob/2026.11.2/orchestration/orchestrator.go

Validation

Initial `swift test`: 101 tests executed, 4 skipped, zero failures. Three packaged-runtime
checks lacked their optional asset environment variables; a keyboard focus test
skipped because its fixture window could not activate. The Stable Link lifecycle,
native proof/discovery and connector diagnostics tests passed.
`python3 scripts/test-release-tools.py`: 6 tests passed. `git diff --check` passed.
Live tunnel behavior and a real core/app restart remain unverified.

After phase, helper-exit and fresh-manager coverage: `swift test` completed with
104 tests, 4 skipped, zero failures. All six Stable setup lifecycle cases passed.
The same optional runtime asset and fixture-window checks were skipped.

Request attribution instrumentation

The failure line now has proof-route=match|mismatch|unknown and
core-proof=seen|unseen|unknown. Applied route comparison accepts only the bounded
shape this helper provisions, compares effective origin options transiently,
and retains no raw configuration. Unsupported earlier wildcard/path expressions,
missing comparison fields, absent version, or oversized lines yield unknown.
Rejected updates retain the last successful observation. Each GET snapshots the
observation before dispatch and after completion; an intervening/late update
cannot be credited to that GET.
Only canonical lowercase ASCII hostname labels can be skipped as nonmatches;
earlier uppercase, IDNA or otherwise unsupported names yield unknown. Pending
pipe callbacks and partial/discarded frames also yield unknown at a boundary.
A thread-safe output revision is advanced before actor queueing, so bytes already
received cannot leave the previous match visible while consumption is pending.
These snapshots describe events the helper observed, not bytes still inside the
child or a historical remote request responder.

A new core may include proofRequestSeen on the existing revoke reply. The Mac
uses it only for the matching private request, instance, Start, unexpired proof,
and transport submission/receive epochs. Submission is stamped before revoke
advances the epoch. A reset after the failure check but before revoke submission,
or between receiving a reply and resuming its waiter, therefore remains unknown.
Older cores and lost/expired replies stay
unknown. This evidence never changes proof verification, commit, retirement, or
priority Stop. It describes whether the exact challenge selected proof at least
once during the generation, not which retry or replica returned the terminal
response. Header guesses are not used as attribution.

Offline validation includes a real core controller with TLS on loopback,
connected through synthetic private IPC to normal Mac Start and the native proof
checker. One proxy returns 404 before forwarding; another forwards the exact GET
to the staged core and substitutes 404. They report unseen/seen respectively and
both stay Off with zero commits. The unaltered case reaches Online and preserves
the reservation. A fake connector is used; no tunnel or installed app is started.
The workflow pins the fixture's core commit for both native architectures.
Local reproduction uses SWITCHBOARD_TEST_ATTRIBUTION_CORE (checkout root) and
SWITCHBOARD_TEST_ATTRIBUTION_NODE (Node 24 executable), then swift test.

Attribution validation: full swift test with the real-core fixture configured
completed with 110 tests, four skipped, zero failures. The same three optional
packaged-runtime asset checks and one fixture-window activation check skipped.
The real-core attribution integration did run and passed. Core ingress, bridge
and compatibility coverage passed 14 tests; core TypeScript typechecking passed.

Independent review accepted the optional core source and requested conservative
hostname handling, queued/partial-event snapshots, revoke submission epoch binding,
and a canonical runtime archive/manifest package. Regression fixtures cover both
hostname orderings, an event split across a native proof GET, and same-instance
transport re-advertisement queued before revoke submission with normal retirement.
Runtime candidates retain the canonical inner archive name; revision labels belong
on the outer package. Validate and extract them through RuntimeInstaller against
scratch state, never an existing installation, before requesting a live scope.
