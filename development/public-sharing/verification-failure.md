## Diagnosis and plan (before implementation)

TDR-75 reports prolonged Checking public access followed by Off and a generic verification error.
Read-only inspection confirmed installed macOS 0.8.0 and selected arm64 core 0.19.0
at c3093fcf77681d795bc11ba36d2e643ad3170ba7. The macOS checkout is the released
ddb5c65 revision. No live tunnel was started for this investigation.

The installed app's existing unified log has repeated URLSession failures in
the report's time window: all 86 failures are NSURLErrorDomain -1003, with resolver
NoSuchRecord. The first failing step is public hostname resolution, after helper
announcement and staging, before TLS or proof retrieval. Neither a provider DNS
propagation failure nor a local resolver policy can be distinguished from these
logs alone. Raw logs and public hostnames are intentionally excluded from this record.

The released controller allows 30 seconds for announcement, then retries proof
for at most 45 seconds (individual HTTPS requests have an 8 second resource
timeout), followed by up to 10 seconds per cleanup IPC and 5 seconds for helper
exit. Its generic error hides the actionable DNS cause. Existing lifecycle tests
replace both native HTTPS proof and discovery with no-op closures; core fixtures
use a directly addressed TLS listener, so neither catches failed public DNS.

Plan: reproduce DNS failure, delayed and missing responses through the native
URLSession verifier in a disposable local fixture. Preserve exact proof, origin,
TLS, redirect and discovery checks. Give verification failures specific recovery
messages without publishing URLs or changing resolver settings. Verify bounded
failure, priority Stop, late-result fencing and successful retry, then run the
relevant native suite. Record any timing-bound correction required by the fixture.
Keep the fix PR draft for independent review and patch coordination by Mika.

## Result

The native verifier reproduces the observed DNS failure using an isolated
URLProtocol transport; no DNS requests or public tunnels are needed. The existing
deadline works: the full production 45-second proof budget returns Off with a
DNS-specific error in 44.7 seconds including local fixture helper retirement.
No timeout correction or resolver override is justified by this evidence.

The patch distinguishes waiting for a helper address from checking public access,
explains the 45-second reachability window, and gives recovery messages for DNS,
connection, timeout, TLS, invalid proof and discovery failures. Messages contain
no unverified URL or raw network error. The warning uses primary native text
color so the longer recovery guidance remains readable.

Verification on Apple Silicon, macOS 27.2, Swift 6.4.2:

- 18 distinct focused native tests passed across the initial and final runs:
  actual default proof budget, failed DNS and
  retry with a fresh hostname, delayed correct proof, incorrect proof, no response,
  cancellation, priority Stop, IPC fencing, retained owner and Stable lifecycle.
  The final run passed 17 tests, excluding only the already verified 45-second
  budget test and adding native discovery success and mismatched-origin coverage.
- The native request with no response expires in 1.2 seconds with a shortened
  proof lifetime. The full controller resolves the same scenario to Off with
  timeout feedback in 2.6 seconds with that shortened lifetime.
- The Stop fixture cancels a pending native request, retires its owned mock helper,
  returns Off and permits Start; no commit is sent. Local readiness is preserved
  throughout failure, Stop and retry. Successful retry publishes the exact Web UI,
  API and MCP URLs only after proof and discovery checks complete.
- 12 core loopback-TLS, production bridge and mixed-version fixtures passed on
  Node 26.8.1. No core changes were needed.
- Rendered checking and DNS-error states at 460 and 560 points in light and dark
  appearances; inspected the narrow layouts. Final feedback-only rerun covers
  the revised copy and warning contrast. Sampled sRGB text/background contrast
  is 12.45:1 in the light warning and 11.6:1 in the dark checking guidance.

Coverage limits: the helper and IPC peer are disposable local fixtures. Native
URLSession networking and cancellation are exercised with URLProtocol responses;
this does not establish a live Cloudflare TLS path or fix external DNS resolution.
Existing core fixtures exercise actual loopback TLS separately. No live tunnel,
system DNS change, installed-app replacement, interactive keyboard/VoiceOver check,
Intel test or release was performed. Independent review and the decision about
any network-specific follow-up or patch release belong to Mika.

## CI compatibility and wording follow-up

The original PR passed independent local review, but both CI architectures rejected
the two unannotated asynchronous Task closures in PublicSharingProofTests as
non-Sendable. The request tasks and their cancellation watchdog now explicitly
use `@Sendable`. No verifier, deadline, IPC or Stop implementation changed.

The checking guidance now explicitly limits 45 seconds to reaching the public
address, and explains that checking API settings and stopping the helper can add
time. It retains the cancellation guidance. Updated light and dark renders fit
at 460 and 560 points.

On Xcode 27.2 / Swift 6.4.2, all 13 affected arm64 proof, lifecycle and IPC tests
passed, including the production proof budget (44.7 seconds), Stop, and retry.
The five PublicSharingProofTests also compiled for x86_64 with complete strict
concurrency checking and passed under Rosetta using an explicitly x86_64 XCTest
runner. SwiftPM's default test helper could not load that architecture in its
arm64 process; direct execution of the same bundle succeeded.

The CI image manifests list Xcode 16.4 as their default; that toolchain is not
installed on this runtime. Local results establish Swift 6.4.2 compatibility,
including Rosetta execution, rather than a native Intel or matching-CI-toolchain
pass. CI must verify the updated head on its own runners. Live DNS/TLS remains
unverified, and Mika owns independent re-verification and release coordination.
