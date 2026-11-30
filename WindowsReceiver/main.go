package main

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"sort"
	"sync"
	"time"
)

//go:embed ui
var assets embed.FS

func randomToken() string {
	var value [24]byte
	if _, err := rand.Read(value[:]); err != nil {
		panic(err)
	}
	return hex.EncodeToString(value[:])
}

func localAddresses() []string {
	list, _ := net.Interfaces()
	var addresses []string
	for _, nic := range list {
		if nic.Flags&net.FlagUp == 0 || nic.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := nic.Addrs()
		for _, a := range addrs {
			ip, _, err := net.ParseCIDR(a.String())
			if err == nil && ip.To4() != nil && ip.IsGlobalUnicast() {
				addresses = append(addresses, ip.String())
			}
		}
	}
	sort.Strings(addresses)
	return addresses
}

type control struct {
	r           *receiver
	host, token string
	quit        context.CancelFunc
	leaseMu     sync.Mutex
	lease       uint64
}

func (ui *control) window(w http.ResponseWriter, req *http.Request) {
	ui.leaseMu.Lock()
	ui.lease++
	sessionLease := ui.lease
	ui.leaseMu.Unlock()
	w.Header().Set("Content-Type", "application/octet-stream")
	w.WriteHeader(200)
	http.NewResponseController(w).Flush()
	tick := time.NewTicker(10 * time.Second)
	defer tick.Stop()
windowOpen:
	for {
		select {
		case <-req.Context().Done():
			break windowOpen
		case <-tick.C:
			out := http.NewResponseController(w)
			out.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if _, err := w.Write([]byte{0}); err != nil {
				break windowOpen
			}
			if err := out.Flush(); err != nil {
				break windowOpen
			}
			out.SetWriteDeadline(time.Time{})
		}
	}
	// Reload hands off the lease. Closing the only window releases the listener.
	time.AfterFunc(4*time.Second, func() {
		ui.leaseMu.Lock()
		defer ui.leaseMu.Unlock()
		if ui.lease == sessionLease {
			ui.quit()
		}
	})
}

func (ui *control) video(w http.ResponseWriter, req *http.Request) {
	id := req.URL.Query().Get("id")
	ui.r.mu.Lock()
	s := ui.r.peer
	if s == nil || s.id != id || s.phase != "streaming" || s.videoOpen {
		ui.r.mu.Unlock()
		http.Error(w, "Видеопоток недоступен", 409)
		return
	}
	s.videoOpen = true
	ui.r.mu.Unlock()
	defer ui.r.disconnect(id, "")
	w.Header().Set("Content-Type", "application/octet-stream")
	w.WriteHeader(200)
	out := http.NewResponseController(w)
	if out.Flush() != nil {
		return
	}
	for {
		select {
		case <-req.Context().Done():
			return
		case <-s.done:
			return
		case packet := <-s.packets:
			out.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if _, err := w.Write(packet); err != nil {
				return
			}
			if err := out.Flush(); err != nil {
				return
			}
			out.SetWriteDeadline(time.Time{})
		}
	}
}

func (ui *control) handler() http.Handler {
	mux := http.NewServeMux()
	files, err := fs.Sub(assets, "ui")
	if err != nil {
		panic(err)
	}
	mux.Handle("/", http.FileServer(http.FS(files)))
	api := http.NewServeMux()
	api.HandleFunc("GET /api/window", ui.window)
	api.HandleFunc("GET /api/video", ui.video)
	api.HandleFunc("GET /api/state", func(w http.ResponseWriter, req *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(ui.r.status(localAddresses()))
	})
	api.HandleFunc("POST /api/start", func(w http.ResponseWriter, req *http.Request) {
		if err := ui.r.start(); err != nil {
			http.Error(w, err.Error(), 409)
			return
		}
		w.WriteHeader(204)
	})
	api.HandleFunc("POST /api/stop", func(w http.ResponseWriter, req *http.Request) { ui.r.stop(); w.WriteHeader(204) })
	for _, decision := range []string{"approve", "reject"} {
		api.HandleFunc("POST /api/"+decision, func(w http.ResponseWriter, req *http.Request) {
			if !ui.r.decide(req.URL.Query().Get("id"), decision == "approve") {
				http.Error(w, "Запрос уже завершён", 409)
				return
			}
			w.WriteHeader(204)
		})
	}
	api.HandleFunc("POST /api/disconnect", func(w http.ResponseWriter, req *http.Request) {
		ui.r.disconnect(req.URL.Query().Get("id"), "")
		w.WriteHeader(204)
	})
	api.HandleFunc("POST /api/quit", func(w http.ResponseWriter, req *http.Request) { w.WriteHeader(204); ui.quit() })
	mux.Handle("/api/", http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if subtle.ConstantTimeCompare([]byte(req.Header.Get("Authorization")), []byte("Bearer "+ui.token)) != 1 {
			http.Error(w, "Нет доступа", 403)
			return
		}
		api.ServeHTTP(w, req)
	}))
	return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.Host != ui.host || (req.Header.Get("Origin") != "" && req.Header.Get("Origin") != "http://"+ui.host) {
			http.Error(w, "Нет доступа", 403)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; frame-ancestors 'none'; object-src 'none'; base-uri 'none'; form-action 'none'")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		mux.ServeHTTP(w, req)
	})
}

func launchWindow(url string) error {
	if runtime.GOOS != "windows" {
		return fmt.Errorf("Окно приёмника предназначено для Windows")
	}
	for _, name := range []string{"ProgramFiles(x86)", "ProgramFiles", "LocalAppData"} {
		base := os.Getenv(name)
		if base == "" {
			continue
		}
		executable := filepath.Join(base, "Microsoft", "Edge", "Application", "msedge.exe")
		if _, err := os.Stat(executable); err == nil {
			if err := exec.Command(executable, "--app="+url).Start(); err == nil {
				return nil
			}
		}
	}
	return exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", url).Start()
}

func run() error {
	cert, err := ephemeralCertificate()
	if err != nil {
		return err
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer ln.Close()
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt)
	defer cancel()
	r := &receiver{cert: cert, address: fmt.Sprintf(":%d", port)}
	defer r.stop()
	ui := &control{r: r, host: ln.Addr().String(), token: randomToken(), quit: cancel}
	server := http.Server{Handler: ui.handler(), ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 8192}
	defer server.Close()
	done := make(chan error, 1)
	go func() { done <- server.Serve(ln) }()
	if err := launchWindow("http://" + ui.host + "/#" + ui.token); err != nil {
		return err
	}
	startupTimeout := time.NewTimer(90 * time.Second)
	defer startupTimeout.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case err := <-done:
			return err
		case <-startupTimeout.C:
			ui.leaseMu.Lock()
			opened := ui.lease != 0
			ui.leaseMu.Unlock()
			if !opened {
				return fmt.Errorf("Не удалось открыть окно приёмника")
			}
		}
	}
}

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}
