# Instant Link never shows a URL: causes and fixes

Audience: anyone maintaining a Switchboard manager on another platform (notably Windows).
The macOS manager had four independent defects. Each one alone stops an Instant Link
from reaching **Online**. Stable Link (custom domain) shares three of them. All four are
fixed in this change; this note explains how to recognise and fix each one elsewhere.

Verified on macOS 27.2 with cloudflared 2026.11.2 and core
`c3093fcf77681d795bc11ba36d2e643ad3170ba7`: after the fixes an Instant Link reached
Online and its public `/` and `/.well-known/oauth-authorization-server` returned 200.

## 1. The verifier probes the hostname before its DNS record exists

**Symptom.** "Checking public access…" for ~45 s, then Off with a DNS error. Logs show
only `NSURLErrorDomain -1003` / NoSuchRecord (the TDR-75 report).

**Cause.** cloudflared announces `https://<words>.trycloudflare.com` before Cloudflare
has published its DNS record. Measured: the tunnel answered through a pinned edge IP
after ~9 s, but the first lookup returned NXDOMAIN. The OS resolver cached that
negative answer, so every retry failed until ~77 s, past the 45 s proof window. The
tunnel was healthy the whole time.

**Fix (macOS).** After the announcement and *before* staging (so the proof clock has not
started), poll Cloudflare DoH until it returns an A record:
`GET https://cloudflare-dns.com/dns-query?name=<host>&type=A` with
`Accept: application/dns-json`, once per second. With that gate the first
system-resolver lookup succeeded at ~6 s. Never touch the system resolver for that host
before DoH answers. If DoH itself is unreachable, continue at once and let normal
verification report the error. See `PublicSharingProof.awaitPublication`.

**Windows.** This is worse there: the DNS Client service caches negative answers
(`MaxNegativeCacheTtl`, default 900 s on many builds). Gate on DoH the same way. Do not
"fix" it with `ipconfig /flushdns`, by bypassing the cache per query, or with a longer
timeout alone: the browser and MCP clients use the same OS cache and would still fail.

**Stable Link.** Rotation creates a new DNS record and verifies it immediately, and a
first Start can follow setup by seconds. Both now wait on DoH the same way.

## 2. The origin certificate cannot be parsed by cloudflared

**Symptom.** The tunnel registers, but every public request returns **502**. cloudflared
logs `could not append the provided origin CA to the cloudflared certificate pool` at
*info* level, so it is easy to miss.

**Cause.** The manager creates the loopback-TLS identity with
`openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1`. macOS `/usr/bin/openssl`
is LibreSSL 3.3.6, which encodes the EC key with *explicit* curve parameters. Go's
`crypto/x509` (cloudflared is Go) accepts only named curves and rejects the certificate
with `x509: invalid ECDSA parameters`. cloudflared then cannot verify
`--origin-server-name switchboard-origin.internal`. Node, which serves the ingress,
accepts the certificate, so the core's fixtures never noticed.

**Fix (macOS).** Add `-pkeyopt ec_param_enc:named_curve`. Identities already stored in
Keychain are detected (no prime256v1 OID in the DER) and regenerated once.

**Windows.** Check what actually generates the identity:
- .NET `ECDsa.Create(ECCurve.NamedCurves.nistP256)` with `CertificateRequest` and CNG
  `BCRYPT_ECDSA_P256_ALGORITHM` produce named curves, so they are fine.
- OpenSSL 3.x defaults to `named_curve`, so it is fine.
- LibreSSL, older OpenSSL builds, and any code path that exports explicit parameters are
  not.

To check, parse the PEM with Go (`x509.ParseCertificate`), or confirm
`openssl x509 -text` shows `ASN1 OID: prime256v1` and not `Field Type: prime-field`.
Add a regression test that runs Go's parser, or checks for the OID, on a freshly
generated identity.

**Stable Link.** Stable uses the same identity, so the same 502 applies: Stable Links
created with the old certificate could not serve traffic either. The core pins the
Stable listener in `<data>/public-ingress.json` (`version`, `port`, `fingerprint256`)
and reports `stable_endpoint_recovery_required` when the fingerprint changes. When the
manager replaces a bad identity, it rewrites that pin with the new fingerprint and the
**same port**, so the Cloudflare route and saved endpoint stay valid. It does this only
when the pin matches the old certificate. Any other mismatch is left for explicit
recovery. Do the same, or Stable users go from "502" to "needs recovery".

## 3. Blocking the UI thread loses the core's status and interrupts the start

**Symptom.** It fails within seconds of Start with a generic "Public access could not be
verified", and the next status is "Stop could not be confirmed". The underlying error is
`PublicSharingIPCError.interrupted`.

**Cause.** The manager polls core status every 2 s and drops the sharing capability if
no status arrives for 8 s. Dropping the capability interrupts every in-flight sharing
request. The Keychain read of the sharing identity ran on the main thread. Whenever
macOS showed a Keychain access prompt (any re-signed build, so after an update too), the
main thread blocked for 30+ s and the start was cancelled.

**Fix (macOS).** Read and write the identity and connector credential off the main
actor (`Task.detached`), then re-check consent before continuing.

**Windows.** Credential Manager and DPAPI rarely prompt, but the rule is general: keep
anything that can block (credential stores, certificate generation, hashing the 38 MB
cloudflared binary, `cloudflared --version`) off the UI/dispatcher thread that services
the status pipe. A stalled status loop looks exactly like a lost core.

## 4. The prepared generation expires during the wait

**Symptom.** "Waiting for public address…" for about a minute, then the core rejects
`stage` (`PublicSharingIPCError.rejected`).

**Cause.** `prepare` returns `expiresAt`; the core closes an unstaged generation 60 s
later. Up to 30 s waiting for the announcement plus a DNS wait can exceed that.

**Fix (macOS).** Bound the DNS wait by `expiresAt − 10 s`, and show "Waiting for public
DNS…" meanwhile.

**Windows.** Use the returned `expiresAt` for any wait between `prepare` and `stage`.

## Not fixed here: quick-tunnel rate limit

trycloudflare allows few new quick tunnels per minute. Rapid retries print
`quick tunnel provisioning failed with status 429` and cloudflared exits. The manager
reports that as "did not announce a valid address". Consider detecting `status 429` in
the helper output and saying "Cloudflare is rate limiting new Instant Links; wait a
minute". When testing, space attempts at least 2–4 minutes apart.

## Quick diagnosis checklist

1. Does the helper announce a URL? If not, look for `429` or a crash.
2. Ask DoH for the host's A record, then `curl --resolve host:443:<ip>`. A 502 there
   points to cause 2, and a 200 or 503 means the tunnel works.
3. Check whether the OS resolver fails for longer than DoH does (cause 1).
4. Is the start interrupted within seconds? Look for UI-thread stalls of 8 s or more
   (cause 3).
5. Is `stage` rejected about 60 s after `prepare`? See cause 4.

When probing by hand, never resolve a fresh host through the OS before DoH answers. Your
own probe poisons the cache for the app.
