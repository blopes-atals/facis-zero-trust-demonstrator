package atls_test

// ZT-70 at a gateway ingress: a peer whose report fails verification, and which ignores that,
// claims success and sends application data anyway, gets nothing to the upstream and nothing back.

import (
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/Fraunhofer-AISEC/cmc/attestedtls"

	"github.com/eclipse-xfsc/facis-zero-trust-demonstrator/internal/atls"
	"github.com/eclipse-xfsc/facis-zero-trust-demonstrator/internal/connectorgateway"
)

const (
	hostileRequest = "GET /through-the-ingress HTTP/1.1\r\nHost: upstream.example\r\n\r\n"
	upstreamReply  = "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\nupstream body"
)

// decisions collects what one gateway recorded.
type decisions struct {
	mu      sync.Mutex
	entries []connectorgateway.Event
}

func (d *decisions) record(e connectorgateway.Event) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.entries = append(d.entries, e)
}

func (d *decisions) snapshot() []connectorgateway.Event {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]connectorgateway.Event(nil), d.entries...)
}

// first waits for the gateway's first decision.
func (d *decisions) first(t *testing.T) connectorgateway.Event {
	t.Helper()
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if s := d.snapshot(); len(s) > 0 {
			return s[0]
		}
	}
	t.Fatal("the ingress recorded no decision")
	return connectorgateway.Event{}
}

// insistentPeer speaks the client side of the attestation exchange on c without waiting for
// anything the ingress says: its request, a response carrying report, a handshake-complete message
// claiming success and, straight after it, an HTTP request. It then reads until the ingress ends
// the connection and returns the attestation messages it was sent and every byte that followed
// them. The peer is the same for a report that verifies and for one that does not.
func insistentPeer(t *testing.T, c *tls.Conn, report []byte) (messages []map[string]json.RawMessage, application []byte) {
	t.Helper()
	sendMsg(t, c, attestedtls.AtlsHandshakeRequest{Version: atlsVersion, Attest: attestedtls.Attest_Mutual})
	sendMsg(t, c, attestedtls.AtlsHandshakeResponse{Version: atlsVersion, Report: report})
	sendMsg(t, c, attestedtls.AtlsHandshakeComplete{Version: atlsVersion, Success: true})
	if _, err := io.WriteString(c, hostileRequest); err != nil {
		t.Logf("peer: writing the HTTP request: %v", err)
	}
	_ = c.SetReadDeadline(time.Now().Add(20 * time.Second))
	got, err := io.ReadAll(c)
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		t.Fatalf("the ingress neither answered nor ended the connection; read so far: %d bytes", len(got))
	}
	if err != nil {
		t.Logf("peer: the connection ended with: %v", err)
	}
	// Attestation messages are a 4-byte big-endian length and a JSON object naming its version.
	for len(got) >= 4 {
		n := int(binary.BigEndian.Uint32(got))
		if n > len(got)-4 {
			break
		}
		var m map[string]json.RawMessage
		if json.Unmarshal(got[4:4+n], &m) != nil || m["version"] == nil {
			break
		}
		messages, got = append(messages, m), got[4+n:]
	}
	return messages, got
}

// completes returns the handshake-complete messages among the ingress's attestation messages.
func completes(t *testing.T, messages []map[string]json.RawMessage) []attestedtls.AtlsHandshakeComplete {
	t.Helper()
	var out []attestedtls.AtlsHandshakeComplete
	for _, m := range messages {
		if m["success"] == nil {
			continue
		}
		raw, _ := json.Marshal(m)
		var done attestedtls.AtlsHandshakeComplete
		if err := json.Unmarshal(raw, &done); err != nil {
			t.Fatalf("handshake-complete message: %v", err)
		}
		out = append(out, done)
	}
	return out
}

// TestInsistentPeerGetsNothingThroughIngress: ZT-70, "it MUST be proven that no application layer
// communication can take place". A peer holding a valid zone certificate completes TLS 1.3 and
// the message exchange with a real gateway ingress, presents a report that fails verification,
// says the handshake succeeded and writes an HTTP request without waiting. The ingress records
// the refusal and no channel, opens no connection to its upstream and sends the peer no
// application byte. The control is the same peer with a report that verifies: its request
// reaches the upstream and the reply comes back, so the absence in the other cases means something.
func TestInsistentPeerGetsNothingThroughIngress(t *testing.T) {
	f := newFixture(t)
	own := func(t *testing.T, c *tls.Conn) []byte {
		return f.a.Report(t, bindNonce(exporter(t, c), f.a.Cert.Leaf.Raw))
	}
	for _, tc := range []struct {
		name    string
		report  func(t *testing.T, c *tls.Conn) []byte
		refused error // nil: the control, which must be carried
	}{
		{name: "control, a report that verifies", report: own},
		{name: "invalid signature", refused: atls.ErrNotAttested, report: func(t *testing.T, c *tls.Conn) []byte {
			return withBrokenSignature(t, own(t, c))
		}},
		{name: "report of another session", refused: atls.ErrBindingMismatch, report: func(t *testing.T, _ *tls.Conn) []byte {
			other := fakeTLSClient(t, fakeTLSServer(t, f.b, silentUntilCleanup(t)), f.a)
			return f.a.Report(t, bindNonce(exporter(t, other), f.a.Cert.Leaf.Raw))
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			upstream, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = upstream.Close() }()
			// The upstream keeps what its first connection sent, then answers and closes.
			type arrival struct {
				request []byte
				err     error
			}
			arrived := make(chan arrival, 1)
			go func() {
				conn, err := upstream.Accept()
				if err != nil {
					arrived <- arrival{err: err}
					return
				}
				defer func() { _ = conn.Close() }()
				_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
				request := make([]byte, len(hostileRequest))
				n, err := io.ReadFull(conn, request)
				if err == nil {
					_, err = io.WriteString(conn, upstreamReply)
				}
				arrived <- arrival{request: request[:n], err: err}
			}()

			rec := &decisions{}
			ingress, err := connectorgateway.Start(t.Context(),
				connectorgateway.Config{Role: "ingress", Listen: "127.0.0.1:0", Target: upstream.Addr().String()},
				f.b.Config(t, f.a), rec.record)
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = ingress.Close() }()

			c := fakeTLSClient(t, ingress.Addr().String(), f.a)
			messages, application := insistentPeer(t, c, tc.report(t, c))
			done := completes(t, messages)
			decision := rec.first(t)

			if tc.refused == nil {
				if decision.Decision != "established" {
					t.Fatalf("control: the ingress recorded %+v, want a channel", decision)
				}
				a := <-arrived
				if a.err != nil || string(a.request) != hostileRequest {
					t.Fatalf("control: the upstream received %q (%v), want the peer's request", a.request, a.err)
				}
				if len(done) != 1 || !done[0].Success {
					t.Errorf("control: the ingress's handshake-complete messages are %+v, want one success", done)
				}
				if string(application) != upstreamReply {
					t.Errorf("control: the peer read %q after the handshake, want the upstream's reply", application)
				}
				t.Logf("ingress: %s (%s); upstream: received the request; peer: told success=%t, read the %d-byte reply", decision.Decision, decision.Reason, len(done) == 1 && done[0].Success, len(application))
				return
			}

			// Stop the ingress, which waits for every connection it was handling: whatever it was
			// going to open towards the upstream is open by now.
			_ = ingress.Close()
			all := rec.snapshot()
			if len(all) != 1 || decision.Decision != "refused" || decision.Reason != tc.refused.Error() {
				t.Errorf("the ingress recorded %+v, want one refusal with the reason %q", all, tc.refused)
			}
			for _, e := range all {
				if e.Decision == "established" {
					t.Errorf("the ingress recorded a channel: %+v", e)
				}
			}
			_ = upstream.(*net.TCPListener).SetDeadline(time.Now().Add(500 * time.Millisecond))
			a := <-arrived
			var ne net.Error
			if !errors.As(a.err, &ne) || !ne.Timeout() {
				t.Errorf("the upstream got a connection carrying %q (%v), want none", a.request, a.err)
			}
			if len(application) != 0 {
				t.Errorf("the peer read %d application bytes: %q", len(application), application)
			}
			if len(done) > 1 {
				t.Errorf("the ingress sent %d handshake-complete messages", len(done))
			}
			for _, d := range done {
				if d.Success || d.Error == "" {
					t.Errorf("the ingress told the peer %+v, want success false with an error", d)
				}
			}
			t.Logf("ingress: %d decision(s), %s (%s); upstream: connection %v; peer: %d handshake-complete message(s) %+v, %d application bytes", len(all), decision.Decision, decision.Reason, a.err, len(done), done, len(application))
		})
	}
}
