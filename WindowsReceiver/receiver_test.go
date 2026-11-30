package main

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestPairingAndVideo(t *testing.T) {
	cert, err := ephemeralCertificate()
	if err != nil {
		t.Fatal(err)
	}
	r := &receiver{cert: cert, address: "127.0.0.1:0"}
	if err := r.start(); err != nil {
		t.Fatal(err)
	}
	defer r.stop()

	// The Mac authenticates this self-signed peer by comparing the connection code.
	dial := func() (*tls.Conn, status) {
		t.Helper()
		c, err := tls.Dial("tcp", r.listener.Addr().String(), &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS12})
		if err != nil {
			t.Fatal(err)
		}
		c.SetDeadline(time.Now().Add(4 * time.Second))
		var nonce [16]byte
		if _, err = rand.Read(nonce[:]); err != nil {
			t.Fatal(err)
		}
		hello := append([]byte("SS01"), nonce[:]...)
		for _, b := range hello {
			if _, err = c.Write([]byte{b}); err != nil {
				t.Fatal(err)
			}
		}
		code := sha256.Sum256(append(bytes.Clone(c.ConnectionState().PeerCertificates[0].Raw), nonce[:]...))
		st := waitForPhase(t, r, "pending")
		if want := fmt.Sprintf("%X", code[:5]); st.Code != want {
			t.Fatalf("code %q, want %q", st.Code, want)
		}
		return c, st
	}
	lost, _ := dial()
	lost.Close()
	waitForPhase(t, r, "")

	denied, st := dial()
	if !r.decide(st.ID, false) {
		t.Fatal("cannot decline pending request")
	}
	var result [1]byte
	if _, err := io.ReadFull(denied, result[:]); err != nil || result[0] != 0 {
		t.Fatal("expected rejection", result, err)
	}
	denied.Close()
	waitForPhase(t, r, "")

	sender, st := dial()
	defer sender.Close()
	if !r.decide(st.ID, true) {
		t.Fatal("cannot approve pending request")
	}
	if _, err := io.ReadFull(sender, result[:]); err != nil || result[0] != 1 {
		t.Fatal("expected approval", result, err)
	}
	waitForPhase(t, r, "streaming")
	frame := []byte{0, 0, 0, 7, 1, 0, 0, 0, 1, 0x67, 0x42}
	if _, err := sender.Write(frame); err != nil {
		t.Fatal(err)
	}

	ui := &control{r: r, token: "test-token", host: "127.0.0.1:7000"}
	server := httptest.NewServer(ui.handler())
	defer server.Close()
	video, _ := http.NewRequest("GET", server.URL+"/api/video?id="+st.ID, nil)
	video.Host = ui.host
	video.Header.Set("Authorization", "Bearer "+ui.token)
	client := http.Client{Timeout: 4 * time.Second}
	res, err := client.Do(video)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	got := make([]byte, len(frame))
	if _, err = io.ReadFull(res.Body, got); err != nil || !bytes.Equal(got, frame) {
		t.Fatalf("video %x %v", got, err)
	}
	// Corrupt length must end the session before allocating the indicated size.
	if _, err = sender.Write([]byte{255, 255, 255, 255}); err != nil {
		t.Fatal(err)
	}
	if st := waitForPhase(t, r, ""); st.Error == "" {
		t.Fatal("missing invalid-frame error")
	}
}

func waitForPhase(t *testing.T, r *receiver, phase string) status {
	t.Helper()
	for start := time.Now(); time.Since(start) < 3*time.Second; {
		st := r.status(nil)
		if st.Phase == phase {
			return st
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("did not reach %q: %+v", phase, r.status(nil))
	return status{}
}

func TestControlAccess(t *testing.T) {
	ui := &control{r: &receiver{}, host: "127.0.0.1:7000", token: "browser-token"}
	for _, tc := range []struct {
		host, origin, token string
		code                int
	}{
		{ui.host, "", "", 403},
		{"evil.test", "", "Bearer browser-token", 403},
		{ui.host, "http://evil.test", "Bearer browser-token", 403},
		{ui.host, "", "Bearer browser-token", 200},
	} {
		req := httptest.NewRequest("GET", "http://"+tc.host+"/api/state", nil)
		req.Header.Set("Origin", tc.origin)
		req.Header.Set("Authorization", tc.token)
		w := httptest.NewRecorder()
		ui.handler().ServeHTTP(w, req)
		if w.Code != tc.code {
			t.Fatalf("host=%q origin=%q got %d want %d", tc.host, tc.origin, w.Code, tc.code)
		}
	}
}
