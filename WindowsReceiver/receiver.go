package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"fmt"
	"io"
	"math/big"
	"net"
	"sync"
	"time"
)

const port = 49152
const maxPacket = 8 << 20

func ephemeralCertificate() (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return tls.Certificate{}, err
	}
	cert := &x509.Certificate{
		SerialNumber: serial, Subject: pkix.Name{CommonName: "ZaKray Receiver"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(1, 0, 0),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, nil
}

type session struct {
	id              string
	conn            net.Conn
	phase, code, ip string // protected by receiver.mu
	videoOpen       bool
	decision        chan bool
	packets         chan []byte
	done            chan struct{}
}
type receiver struct {
	mu        sync.Mutex
	cert      tls.Certificate
	address   string
	listener  net.Listener
	peer      *session
	lastError string
}

func (r *receiver) start() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.listener != nil {
		return nil
	}
	ln, err := net.Listen("tcp4", r.address)
	if err != nil {
		return err
	}
	r.listener = ln
	r.lastError = ""
	go r.accept(ln)
	return nil
}

func (r *receiver) stop() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.listener != nil {
		r.listener.Close()
		r.listener = nil
	}
	if r.peer != nil {
		r.endLocked(r.peer, "")
	}
	r.lastError = ""
}

func (r *receiver) endLocked(s *session, reason string) {
	if r.peer != s {
		return
	}
	close(s.done)
	s.conn.Close()
	r.peer = nil
	r.lastError = reason
}

func (r *receiver) accept(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		r.mu.Lock()
		if r.listener != ln || r.peer != nil {
			r.mu.Unlock()
			conn.Close()
			continue
		}
		ip, _, _ := net.SplitHostPort(conn.RemoteAddr().String())
		s := &session{id: randomToken(), conn: conn, phase: "handshake", ip: ip, decision: make(chan bool, 1),
			packets: make(chan []byte, 2), done: make(chan struct{})}
		r.peer = s
		r.lastError = ""
		r.mu.Unlock()
		go func() {
			err := r.receive(s)
			reason := ""
			if err != nil && err != io.EOF {
				reason = err.Error()
			}
			r.mu.Lock()
			r.endLocked(s, reason)
			r.mu.Unlock()
		}()
	}
}

func (r *receiver) receive(s *session) error {
	c := tls.Server(s.conn, &tls.Config{Certificates: []tls.Certificate{r.cert}, MinVersion: tls.VersionTLS12})
	c.SetDeadline(time.Now().Add(10 * time.Second))
	var hello [20]byte
	if _, err := io.ReadFull(c, hello[:]); err != nil {
		return err
	}
	if string(hello[:4]) != "SS01" {
		return fmt.Errorf("Несовместимая версия протокола")
	}
	hash := sha256.New()
	hash.Write(r.cert.Certificate[0])
	hash.Write(hello[4:])
	r.mu.Lock()
	s.code = fmt.Sprintf("%X", hash.Sum(nil)[:5])
	s.phase = "pending"
	r.mu.Unlock()

	// A sender closing its pairing dialog immediately frees the receiver for another Mac.
	c.SetReadDeadline(time.Time{})
	type firstByte struct {
		value byte
		err   error
	}
	incoming := make(chan firstByte, 1)
	go func() {
		var b [1]byte
		_, err := io.ReadFull(c, b[:])
		incoming <- firstByte{b[0], err}
	}()
	var approved bool
	select {
	case early := <-incoming:
		if early.err != nil {
			return early.err
		}
		return fmt.Errorf("Видеоданные поступили до подтверждения")
	case approved = <-s.decision:
	case <-s.done:
		return nil
	case <-time.After(2 * time.Minute):
	}
	c.SetWriteDeadline(time.Now().Add(5 * time.Second))
	decision := byte(0)
	if approved {
		decision = 1
	}
	if _, err := c.Write([]byte{decision}); err != nil {
		return err
	}
	if !approved {
		return nil
	}
	c.SetDeadline(time.Time{})
	r.mu.Lock()
	s.phase = "streaming"
	r.mu.Unlock()
	var header [4]byte
	first := true
	for {
		// A still desktop need not send frames. A partially sent frame must finish promptly.
		c.SetReadDeadline(time.Time{})
		if first {
			b := <-incoming
			if b.err != nil {
				return b.err
			}
			header[0] = b.value
		} else if _, err := io.ReadFull(c, header[:1]); err != nil {
			return err
		}
		c.SetReadDeadline(time.Now().Add(10 * time.Second))
		if _, err := io.ReadFull(c, header[1:]); err != nil {
			return err
		}
		size := binary.BigEndian.Uint32(header[:])
		if size < 5 || size > maxPacket {
			return fmt.Errorf("Неверный размер видеокадра")
		}
		packet := make([]byte, 4+size)
		copy(packet, header[:])
		if _, err := io.ReadFull(c, packet[4:]); err != nil {
			return err
		}
		flag := packet[4]
		annex := packet[5:]
		if flag > 1 || (first && flag != 1) || !(bytes.HasPrefix(annex, []byte{0, 0, 1}) || bytes.HasPrefix(annex, []byte{0, 0, 0, 1})) {
			return fmt.Errorf("Неверный видеокадр H.264")
		}
		first = false
		select {
		case s.packets <- packet:
		case <-s.done:
			return nil
		}
	}
}

type status struct {
	Listening bool     `json:"listening"`
	Addresses []string `json:"addresses"`
	ID        string   `json:"id"`
	Phase     string   `json:"phase"`
	Code      string   `json:"code"`
	IP        string   `json:"ip"`
	Error     string   `json:"error"`
}

func (r *receiver) status(addresses []string) status {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := status{Listening: r.listener != nil, Addresses: addresses, Error: r.lastError}
	if s := r.peer; s != nil {
		out.ID, out.Phase, out.Code, out.IP = s.id, s.phase, s.code, s.ip
	}
	return out
}

func (r *receiver) decide(id string, approve bool) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	s := r.peer
	if s == nil || s.id != id || s.phase != "pending" {
		return false
	}
	s.phase = "decided"
	s.decision <- approve
	return true
}

func (r *receiver) disconnect(id string, reason string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.peer != nil && r.peer.id == id {
		r.endLocked(r.peer, reason)
	}
}
