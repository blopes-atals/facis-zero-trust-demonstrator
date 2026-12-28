# Proposal: check the first attestation request before CMC acts on it

Status: draft for the lead's review. Design only, no code. Applies to ZT-29 and ZT-30, the receive side.
Code read for this proposal: the integration candidate at `f2d434f1`, and CMC v0.9.15 from the module cache (the version ADR-0010 pins). Spikes ran on the candidate at `e508178d` and `6cd97af4`.

Candidate versions, checked with `git diff --stat <commit> f9ec69d0 -- internal/atls` (re-run on 28 Dec):
- from `e508178d` and from `6cd97af4`: no difference;
- from `f2d434f1`: one file, `internal/atls/error_message_test.go` (108 insertions, 36 deletions). The non-test code is identical.

Line numbers in `internal/atls` refer to `f9ec69d0`; in `attestedtls/` and `attestationreport/` to CMC v0.9.15; in `crypto/tls` to Go 1.27.0; in `entrytap.go` to the second spike's copy (`.opsx/plans/ask-entry-tap-error-msg/spikes/s1/internal/atls/`).

The spike logs and copies under `.opsx/plans/` are kept outside this repository; ask for them if you want to check a run.

## Problem

CMC decodes the peer's first message itself and reports on it before our code sees it:

1. `atlsHandshakeStart` sends our request, then calls `receiveAtlsRequest(conn)` (`attestedtls/attestation.go:134`).
2. That function reads one frame with `Read`, which allocates whatever length the 4-byte prefix declares, up to 4 GB (`attestedtls/backend.go:57`).
3. It picks JSON or CBOR from the bytes, decodes into `AtlsHandshakeRequest` and checks only the version (`attestation.go:298-323`).
4. The caller then compares the mode (`checkAttestationMode`, `attestation.go:453`) and calls `obtainAR(cc, nonce, req.Cached)` (`attestation.go:159`).

Two things are lost before step 4:
- **A missing mode.** `attest` is a value field, so an absent mode decodes to 0, which means mutual attestation. In the case pinned by `TestCMCFindingN6ErrorBeforeRequest` (and demanded by `TestMalformedFirstMessageGetsNoReport`), the first message is a handshake-complete message with an error (`{"version","success","error"}`). It decodes as a valid mutual request and a report is generated.
- **The size.** Nothing bounds the frame or the `cached` list before the report is produced.

The serializer we configure is used only for sending, and the CMC listener requires a concrete `*tls.Conn` (`attestedtls/listener.go:69-72`). Neither gives us a hook on the received request.

## Where our code can see the request first

For every connection except the one-sided dialer's, the wrapper owns the TCP connection and builds the TLS session on top of it:
- the listener, in all modes: `tls.Server(raw, cfg)` (`internal/atls/listener.go:188`);
- the mutual dialer: `tls.Client(raw, cfg)` (`internal/atls/conn.go:372`).

In both cases it then hands the `*tls.Conn` to CMC through a one-shot `attestedtls.Listener`. The bytes CMC reads come from `raw`, which belongs to the wrapper.

## Proposed design: a tap under TLS that holds back the first frame

1. **Secrets for one connection.** Each connection's `tls.Config` clone gets a `KeyLogWriter` that keeps the peer-direction secrets in memory for that connection only:
   - `CLIENT_HANDSHAKE_TRAFFIC_SECRET` and `CLIENT_TRAFFIC_SECRET_0` on the listener;
   - the `SERVER_*` pair on the dialer.
   
   They are never written anywhere and are dropped once the check is done.
2. **Tap.** `raw` is wrapped in a `net.Conn` that splits the incoming stream into TLS 1.3 records (the wrapper enforces TLS 1.3, `config.go:260`).
   - It decrypts a copy of each encrypted record: RFC 8446 key schedule, one of the three TLS 1.3 AEADs (AES-GCM from the standard library, ChaCha20-Poly1305 from `golang.org/x/crypto`, already in `go.mod`).
   - It skips handshake messages: Finished, NewSessionTicket.
   - It collects the plaintext application bytes until it has the 4-byte length and the first frame.
   - **It fails closed until the first frame is checked:** a record it cannot parse is refused, never passed on with the tap switched off. The spiked tap switches itself off for good on a record type outside 20–23, a version major byte other than 3, or an oversized record, when it is not yet holding first-frame bytes (`entrytap.go:167-172`). Once the version is negotiated `crypto/tls` refuses such a record anyway (version `crypto/tls/conn.go:658`, size `:672`, type `:409` on encrypted records). But in the peer's first handshake record it accepts any version below `0x1000` (`conn.go:663-671`). So a ClientHello sent with record version `0x0403` turns the tap off, and the first request then reaches CMC unchecked. Found by reading, not run.
   - **It must frame the first message exactly as CMC does.** CMC reads the 4-byte length with one `Read` and ignores how many bytes came back; only the body uses `io.ReadFull` (`attestedtls/backend.go:59-74`). `tls.Conn.Read` returns at most what one record holds. The spiked tap joins the bytes of all records and takes the first four (`entrytap.go:278-281`). If the peer splits the length over two records, the two disagree on where the body starts: CMC can decode a request without a mode while the tap sees a body that is not JSON and passes it. So a first application record that carries data but fewer than 4 bytes is refused. Found by reading, not run.
   - It passes records through to `tls.Conn` unchanged, but **holds back every record that carries bytes of the first frame** until the check is done. CMC therefore cannot decode the request, and cannot call `obtainAR`, before we have decided.
3. **Check: refuse only what CMC would accept.** CMC already refuses a frame that is neither JSON nor CBOR (`attestationreport/serializer.go:41-56`: JSON first, then CBOR), has another version, or names an unknown or a different mode. It does so before it asks for a report, and it sends its own error message. The tap passes those cases through unchanged: refusing them in the tap broke the error-message tests, whose peers expect CMC's exchange. The tap refuses:
   - a JSON frame without `attest`, on a mutual end (the N6 case: an absent mode decodes as mutual);
   - an `attest` of `null`, on a mutual end. Any other invalid value passes through, because CMC refuses it itself: a wrong type fails to decode, and an unknown number is an unknown mode. The spiked tap misses `null`: Go decodes `null` into an int without error and leaves 0, so the spike counts the mode as present (`entrytap.go:364-368`). CMC's `Attest` is a plain `AttestSelect uint32` with no `UnmarshalJSON` (`attestedtls/attestation.go:36`, `config.go:27`), so it also stays 0, read as mutual, and a report is generated. Found by reading, not run;
   - a member other than `version`, `attest`, `cached` and `extendedReport`, matched case-insensitively as Go's JSON decoder matches them;
   - a member that appears twice, whether or not the two differ in case. For a key repeated with the same spelling the spiked tap keeps only the last value; for keys that differ in case it checks each one and passes the frame if any looks like another version. CMC decodes both in order, and a `null` leaves the earlier value in place. With `{"version":"1.2.0","version":null}` or `{"version":"1.2.0","Version":null}` the tap reads another version and passes the frame, and CMC keeps `1.2.0` and accepts it with the mode absent. Found by reading, not run;
   - a CBOR first request, which CMC also accepts (`ar.DetectSerialization`) and the tap cannot check as JSON; or the tap checks CBOR as well (decision 3);
   - more additional bytes (the frame minus the mandatory version and mode, which is how the sender-side test counts them) than the allowance A;
   - a declared length above the mandatory part plus A, refused from the 4-byte prefix before anything is buffered.
4. **Refusal, with an error message (ZT-33).**
   - The tap records the reason in the connection's recorder, so the wrapper returns `ErrPlainTLS` from that reason, not by parsing CMC's text. No report is requested and no application data is exchanged.
   - The tap returns a read error to `tls.Conn` and writes nothing itself. **CMC then sends the ZT-33 error message.** Its listener sends its handshake-complete message with `success: false` even when the handshake start failed (`attestedtls/listener.go:108-113`), then closes (`listener.go:50-52`).
   - The listener and the mutual dialer both go through that path. The peer receives exactly one machine-readable message, 300 to 320 bytes, whose text ends with the tap's reason; the connection closes about 1 ms or less after the peer's bad frame (the clock starts when the peer has sent it). Shown by the second spike (execs 3 and 8, the chosen arm), below.
   - Rejected: (a) a substitute frame that CMC refuses itself, which works but re-encrypts records and reads as a version mismatch; and (b) a message written by the wrapper, which gives the peer two messages and cannot be written after `Accept`, because CMC has closed the connection by then.
5. **After the first frame** the tap only passes bytes through. The same mechanism can also check the second inbound frame, the peer's response, for the ZT-30 rule (bytes besides the report ≤ the report; 64 bytes for a version-only response). That is the oversized-response test W13 asks for.

**Allowance A (needs the Q24 decision).**
- A request that asks us for a report: A = the length of the last report this end produced in this process. Before the first report, A = 0.
- A request that asks us for no report: A = 0.

This fits how CMC behaves. A peer with a cold cache advertises nothing, and it only has cache keys after a connection in which we produced a report. Our own sender already sends zero additional bytes (the sender fixes now in the candidate).

## The two properties the lead asked to see

### 1. The refusal happens before this end produces any report

**Why, from the code.** In CMC the only call that produces a report is `obtainAR(cc, nonce, req.Cached)` (`attestedtls/attestation.go:159`, its only call site; each backend implements it, `grpc.go:55` for cmcd). It runs only after `receiveAtlsRequest` has returned the decoded request (`attestation.go:134`). The tap holds back every record that carries bytes of the first frame, so `receiveAtlsRequest` cannot return before the tap has decided:
- when the tap refuses, `tls.Conn` gets a read error, `atlsHandshakeStart` returns early, and `obtainAR` is never reached;
- when the tap passes a case through to CMC (neither JSON nor CBOR, another version, another or unknown mode), CMC refuses it in `receiveAtlsRequest` or `checkAttestationMode` (`attestation.go:453`). Both are also before `obtainAR`.

This holds only once the tap also refuses or checks CBOR (decision 3). CMC accepts a well-formed CBOR first request (`serializer.go:48`), and the spiked tap passes every body that is not a JSON object (`entrytap.go:350`), so a CBOR request reaches `obtainAR` unchecked. It also needs the other rules of design steps 2 and 3: refuse a first record whose version major byte is not 3, frame the first message as CMC does, and refuse a `null` mode and repeated members.

**Shown by running code** (stand-in cmcd; `CmcdCalls()` counts (reports, verifications), and "zero cmcd calls" below means zero of both. The peer-cache lookup that CMC makes before it reads the first message is not counted):

| Evidence | Result |
|---|---|
| `TestMalformedFirstMessageGetsNoReport`, existing and unchanged. Red without the tap: expected, since nothing in today's code refuses that message. It failed in my run of `internal/atls -race` at `fe724342`, a local commit since replaced (`f9ec69d0` plus the two one-sided fixes, which do not change how the first request is handled); that log was not kept, and no spike log runs it without the tap | passes with the tap in both spikes: zero reports from the listener's cmcd (spike 1 exec 7; spike 2 exec 8, `spike.sh n`, the chosen arm) |
| `TestEntryTapSpike`: no mode, unknown member, and `cached` with 64 keys of 64 characters, above the spike's fixed 1024-byte limit (`tapMaxCached`), not the allowance A (3 listener cases in spike 1; 8 cases on the listener and the dialer side in spike 2) | zero cmcd calls and refusal `ErrPlainTLS` in every case. Spike 1 prints `CmcdCalls() = (0, 0)` (exec 7). Spike 2 asserts it, so the test fails otherwise, and the test passes (execs 3 and 8, the chosen arm) |

Evidence: `.opsx/plans/ask-entry-tap-feasible/spikes/s1/exec.log` and `.opsx/plans/ask-entry-tap-error-msg/spikes/s1/exec.log`.

**Not shown for property 1, to be tested in the entry-check change:**
- CBOR first requests (decision 3): a JSON-only tap passes them through unchecked today.
- Repeated members, with the same spelling or differing only in case (`attest` and `Attest`), which Go's decoder folds into one field.
- A length prefix split over two records.
- A declared length above the bound, refused from the prefix before anything is buffered.
- `"attest": null`, and a first handshake record whose version major byte is not 3.

The split length, the repeated member (same spelling or differing in case), the `null` mode and the record version are gaps of the spiked tap, found by reading (design steps 2 and 3).

### 2. The connection closes within the deadline, even when the other side goes silent

**Why, from the code.** The tap does not add a deadline of its own and needs none:
- It embeds the raw connection (`net.Conn`), so `Close` and the `Set*Deadline` calls reach the TCP connection directly.
- The wrapper's existing handshake deadline closes the `tls.Conn` when it passes (`context.AfterFunc`, `internal/atls/listener.go:192` and `conn.go:376` in `dialOwned`). That close reaches the TCP connection through the tap and ends any `Read` the tap is blocked in, whether it is waiting for the first record or holding records back.
- `tls.Conn.Close` can delay that close. Once the handshake is complete and no `Write` is in flight, it first sends a close-notify alert, with a 5 s write deadline, and only then closes the TCP connection (`crypto/tls/conn.go:1444-1449`, `closeNotify` at `:1470-1483`). The alert waits only if the socket's send buffer is full, which needs a peer that has stopped reading after this end wrote a lot. On the entry path this end has sent only its handshake, its own request and at most one error message: a few KB, well below the kernel's send buffer. So the close can come up to 5 s late. On this path that is not expected but not tested: no test has a peer that lets this end's send buffer fill, and the ends that time out after the first frame may already have sent a report. The measured closes (10.005 s against a 10 s deadline, below) come from peers that keep reading.
- After a refusal, the read error on `tls.Conn` stays in place. CMC writes its handshake-complete message, its attempt to read the peer's own message fails at once, and CMC closes the connection (`listener.go:50-52`) without waiting for a peer that has gone silent.

**Shown by running code**, with the tap in place:

| Situation | Evidence | Result |
|---|---|---|
| Peer sends a bad first frame, then stays silent | `TestEntryTapSpike`: the hand-made peer only reads after its frame | the peer sees the connection closed **about 1 ms or less after it sent its bad frame** (rounded to the millisecond), having received CMC's one error message, well within the 3 s `HandshakeTimeout` (spike 2 execs 3 and 8, the chosen arm: "stream closed=true after 0s" or "after 1ms") |
| Peer completes TLS, then stays silent: the tap is waiting for the first record | `TestErrorMessageSilentCloses` (listener and dialer) | closed at the deadline: listener 998.8 ms, dialer 1.0005 s, against a `HandshakeTimeout` of 1 s (spike 2 exec 12, the chosen arm's `go test ./internal/bdd`, which records the close times). In exec 8's whole-package run, which prints only failures, no failure is reported for it |
| Same, but only the dialer's return is checked | `TestSilentServerTimesOut` | `Dial` returns `ErrHandshakeTimeout` in time; the test does not check the close. No failure reported in exec 8 |
| Peer's first frame has been passed on; the peer reads this end's error message, then stays silent (in 18 of the 26 cases it had also sent its response; in `TestErrorMessageDialerClosesOnSilentPeer` it first sends application bytes) | `TestErrorMessageListenerSilentPeer`, `TestErrorMessageDialerSilentPeer` (PASS lines in exec 8), `TestErrorMessageDialerClosesOnSilentPeer` (no failure reported in exec 8) | closed at the deadline: the 26 silent-peer cases between 963 ms and 999.5 ms, against `silentTimeout` = 1 s (`error_message_test.go:195`); `TestErrorMessageDialerClosesOnSilentPeer` 10.005 s against the default 10 s (spike 2 exec 12). The first times run from the error message, the 10.005 s from the start of `Dial` |

**Not shown, to be tested in the entry-check change:**
- A peer that sends a valid first frame and then never sends its response.
- A peer that goes silent **in the middle** of its first frame, while the tap holds records back. The reasoning above covers it, but no test sends a partial frame. New test: send the prefix and half the body, then stay silent; the connection must close at `HandshakeTimeout` plus slack, with zero reports.
- A close delayed by the close-notify alert (up to 5 s): a peer that stops reading while this end still has bytes to write.
- A declared length above the bound while the peer is still sending. The tap refuses on the prefix; closing with unread data can reset the connection, which could lose CMC's error message. The deadline still holds, because the close is immediate.

**Known limitation: property 2 does not hold on the one-sided dialer.** The tap does not cover that path at all: CMC's own `Dial` owns the connection (`attestedtls/dialer.go:48`). The wrapper's `Dial` returns at the deadline, but the connection is not closed then:

- after a failed attestation, CMC's `Dial` returns no connection and does not close it (`dialer.go:93-95`, N8). It stays open until a garbage collection closes the socket; `TestOneSidedDialerKeepsConnection` pins this;
- with a peer that goes silent after TLS, the connection stays open while CMC waits. CMC's `Dial` bounds only the TCP connect and the TLS handshake (`dialer.go:46-47`), not the attestation reads (Finding 2). The 10 s read deadline at `listener.go:60` is the listener's, not the dialer's.

The one-sided fix in `dec/atls-one-sided-fixes` (and in `feat/zt29-atls-sender-fixes`) covers only a slow `PeerVerifier` on that dialer: it stops waiting for the verifier at the deadline, CMC then tells the server `success: false`, and the server closes the connection. The dialer's own socket is still left to a garbage collection (N8), and if the server does not close, the connection stays open.

## Both roles, and what valid peers notice

| Path | Covered | How |
|---|---|---|
| Listener (server), all modes | yes | tap on `raw` under `tls.Server` |
| Dialer (client), mutual mode (the gateway) | yes | tap on `raw` under `tls.Client` |
| Dialer, one-sided modes | **no** | CMC's `Dial` makes its own TCP connection (`attestedtls/dialer.go:48`), so there is no `raw` for us to wrap. Only the channel probe uses this path; the gateway requires mutual mode. |

Effect on valid peers:
- Not one byte on the wire changes.
- A valid request is delivered as it arrived, after one extra decryption of the records that carry it (about 30 bytes from our own sender).
- A plain CMC peer passes as long as its cache advertisement fits within A.

## Alternatives not proposed

- **A gate between CMC and cmcd** (an in-process gRPC proxy at `obtainAR`). It sees `req.Cached` but neither the frame nor a missing mode, so it would only be partial.
- **Our own implementation of the attested handshake** in place of CMC's listener. It gives full control, but it duplicates the nonce binding and departs from ADR-0010, so it would need a new ADR.
- **Patching or forking CMC.** Excluded by ADR-0010 and by the task.
- **No design.** Then the two exceptions of Q24 are requested instead.

## Risks

- The error message on a refusal relies on CMC still sending it after a failed start, as v0.9.15 does. The change keeps a test that pins it.
- The wrapper takes on security-sensitive record parsing and key derivation, about 420 lines in the first spike and 507 in the second, which also holds the two rejected arms, plus tests. It relies only on RFC 8446 and the standard `KeyLogWriter` API, not on internals of `crypto/tls`.
- Per-connection traffic secrets are held in process memory until the first frame is checked. Their exposure has to be reviewed with ops-security.
- `KeyLogWriter` is documented as a debugging aid, and a reviewer may object to it in production code. The use would be recorded in `docs/attested-channel.md`, with the reason.

## Tests (for the later change)

- `TestMalformedFirstMessageGetsNoReport` (candidate `e508178d`; expected red today, see the note in property 1) turns green **unchanged**: both subtests give zero cmcd calls and `ErrPlainTLS`, and the hand-made-client subtest allows at most one failure frame. The same change:
  - keeps its entry in `zt29Tests` (`internal/bdd/attested_channel_rows_test.go`);
  - removes `TestCMCFindingN6ErrorBeforeRequest`, which records today's behaviour (the approved limitation) and fails as soon as the check works;
  - removes that test's entry in `zt33Tests` and the N6 departure, both in `internal/bdd/attested_channel_error_rows_test.go`;
  - updates the limitation record (N6 in `docs/attested-channel.md` and `docs/specifications.md`, and the ZT-33 evidence that cites it).
- New tests, for the listener and the mutual dialer:
  - a request without a mode;
  - an unknown key;
  - a CBOR request (if JSON-only is agreed);
  - `cached` above A;
  - a declared length above the bound (no allocation);
  - an oversized response.

  Each must give zero application bytes and **an error message received by the peer** (ZT-33). All but the oversized response must also give zero report calls. An oversized response arrives after this end has asked for its own report, so that test checks instead that the peer's report is never verified (zero verification calls).
- A peer that sends the prefix and half of its first frame, then stays silent: the connection closes at `HandshakeTimeout` plus slack, with zero report calls.
- Fail-closed cases, all found by reading the spike, each with zero report calls:
  - `"attest": null` on a mutual end: refused;
  - a ClientHello whose record version major byte is not 3 (for example `0x0403`), followed by a request without a mode: refused, or the handshake fails;
  - a length prefix split over two records, with a body that CMC would decode as a request without a mode: refused;
  - `{"version":"1.2.0","version":null}` and `{"version":"1.2.0","Version":null}`: refused.
- Repeated members differing only in case (`attest` and `Attest`): refused, with zero report calls.
- Existing tests that must keep passing unchanged:
  - the error-message families (`TestErrorMessageFromListener`, `TestErrorMessageFromDialer`, `TestErrorMessageListenerSilentPeer`, `TestErrorMessageDialerSilentPeer`, `TestErrorMessageRelaysPeerText`);
  - `TestModesMustMatch`.

  The spike broke both families when the tap also refused cases CMC handles; that is why the check is narrowed.
- The channel-loss tests (`TestChannelPeerGoneIsEOF`, `TestChannelLostOnReset`, `TestChannelLostOnTLSAlert`) assert that TLS runs over `*net.TCPConn`. The tap gets an `Unwrap() net.Conn` method, and the test helper `rawConn` in `channel_test.go` is changed to follow it; the tap-side change alone is not enough.
- Valid peers: all existing suites, the 18 size cases with the standalone cmcd, and one plain-CMC peer with a warm cache.

## Decisions for the lead

1. Is the tap approach acceptable (`KeyLogWriter` and record parsing in the wrapper), or should we go straight to the Q24 exceptions?
2. Allowance A as defined above (Q24, size part).
3. Accept JSON only on receive (every ZTD end sends JSON), or also check CBOR? This is now required, not optional: the second spike found, by reading the code and not by a run, that CMC accepts a CBOR first request, which a JSON-only tap lets through unchecked.
4. One-sided dialer: record it as a known limitation, or move that path off CMC's `Dial`, which needs a further design?
5. ~~How the tap's refusal sends its ZT-33 error message.~~ Settled by the second spike: neither (a) nor (b). The tap returns a read error, and CMC sends the message itself. Nothing left to decide unless the lead prefers otherwise.

## Feasibility: spike result (28 Dec)

Spike `ask-entry-tap-feasible`, at candidate `e508178d`, network off. Evidence is in `.opsx/plans/ask-entry-tap-feasible/spikes/s1/`, summary in `.opsx/plans/ask-entry-tap-feasible.md`.

**Verdict: confirmed.** A tap on `raw` holds back the first frame without changing CMC:
- `TestMalformedFirstMessageGetsNoReport` passes **unchanged**;
- a request without a mode, one with `cached` above the spike's fixed 1024-byte limit (not the allowance A) and one with an unknown member each give zero cmcd calls and `ErrPlainTLS` from the recorded reason;
- valid handshakes pass (mutual, both mode-on-the-wire tests), and so do the existing refusal tests (the six mode mismatches, the own-report failures);
- the mutual dialer is covered too.

**What it changed in this proposal:**
- The check is narrowed to what CMC would accept. As first built, the tap also refused cases CMC handles itself, which broke the error-message tests. (I first read this as "the peer gets no error message"; the second spike showed that reading was wrong.)
- Comparing the mode in the tap is dropped. It broke four of the six `TestModesMustMatch` subtests, probably by racing with CMC's own mismatch message, and CMC compares the modes before asking for a report anyway.

**Fragile points:**
- The tap must hand `crypto/tls` one record per `Read`.
- The cipher suite is not logged, so it has to be found by trial authentication.
- The switch from the handshake key to the application key follows the peer's Finished.
- A KeyUpdate before the first frame fails closed (by reading, not run).
- Size of this first spike: about 420 lines.

**Error message on the tap's refusals: settled (second spike, 28 Dec).** Spike `ask-entry-tap-error-msg`, at candidate `6cd97af4`, network off. Evidence is in `.opsx/plans/ask-entry-tap-error-msg/spikes/s1/`, summary in `.opsx/plans/ask-entry-tap-error-msg.md`.

| Arm | Peer receives | Result |
|---|---|---|
| read error only, the tap writes nothing (**chosen**) | exactly one CMC handshake-complete, `success: false`, 300 to 320 bytes, the tap's reason at the end | works: targeted list passes; whole package fails only on the N6 pin |
| (a) substitute frame | one CMC message, 273 to 293 bytes, reading "API version mismatch ... got refused: <reason>" | works, but needs re-encryption, sequence bookkeeping and a forced read failure, and its text misleads |
| (b) the tap writes the message (the wrapper writing it after `Accept` was ruled out by reading, not run) | two frames, the tap's then CMC's | fails: `TestEntryTapSpike` 8 of 8, `TestMalformedFirstMessageGetsNoReport/hand-made_client` |

Run with the narrowed check, for the chosen arm (exec 8, `spike.sh n`). Arm (b) failed, as in the table; arm (a) failed on exec 4; after a fix, its targeted list passed on exec 5 (whole package: only the N6 pin failed). `go test ./internal/bdd` ran only for the chosen arm (exec 12).
- **Passed.** Unchanged, except the channel-loss tests, whose helper was changed, and the new `TestEntryTapSpike`:
  - the five error-message families;
  - `TestModesMustMatch`, `TestMalformedFirstMessageGetsNoReport`, `TestOwnReportFailureRefusesChannel`;
  - the channel-loss tests (their helper `rawConn` in `channel_test.go` was changed to follow `Unwrap()`);
  - `TestEntryTapSpike` on the listener and dialer side, each case with zero cmcd calls, `ErrPlainTLS` and exactly one frame, then the connection closed (the test does not tell an end of stream from a reset).
- **`go test ./internal/bdd`:** godog reports 18 of 18 scenarios passed, but only 7 executed, 3 of them on the attested channel. In the other 11, on the TRAIN zone manager, every step was skipped. `TestErrorMessageSteps` fails only on the N6 pin, which the entry-check change removes with its row.

**Still open (not tested):**
- CBOR first requests (decision 3).
- Whether CMC's message survives the tap refusing a long declared length while the peer is still sending: closing with unread data can reset the connection.
- Repeated members, and a length prefix split over two records.
- `"attest": null` and a first handshake record with a version major byte other than 3: both let the spiked tap's check be bypassed (found by reading, see design steps 2 and 3).
