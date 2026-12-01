// IceTools gateway: first-run admin setup, login, sessions and the tool
// dashboard. nginx asks GET /auth before serving any tool and sends people
// here (/login) when it answers 401.
//
// There is one account. The first visit creates it (/setup); after that the
// setup page is gone and only /login is left. Settings come from the
// environment (see config below); data lives in ICETOOLS_DATA.
package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"html/template"
	"io/fs"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/bcrypt"
)

//go:embed templates/*.html
var templateFS embed.FS

//go:embed static
var staticFS embed.FS

const cookieName = "icetools_session"

// ---- configuration ----

type config struct {
	dataDir     string
	listen      string
	caFile      string // Caddy's local root certificate (served at /ca.crt)
	sessionDays int
	disabled    map[string]bool
	ports       map[string]string // tool id -> published port (tools on their own port)
	urls        map[string]string // tool id -> full URL override (reverse proxy setups)
}

func env(name, def string) string {
	if v := strings.TrimSpace(os.Getenv(name)); v != "" {
		return v
	}
	return def
}

func loadConfig() config {
	days, err := strconv.Atoi(env("SESSION_DAYS", "30"))
	if err != nil || days < 1 {
		days = 30
	}
	c := config{
		dataDir:     env("ICETOOLS_DATA", "/data/gateway"),
		listen:      env("ICETOOLS_LISTEN", "127.0.0.1:9000"),
		caFile:      env("ICETOOLS_CA_FILE", "/data/caddy/pki/authorities/local/root.crt"),
		sessionDays: days,
		disabled:    map[string]bool{},
		ports: map[string]string{
			"omnitools": env("OMNITOOLS_PORT", "7036"),
			"vert":      env("VERT_PORT", "7037"),
		},
		urls: map[string]string{
			"omnitools": env("OMNITOOLS_URL", ""),
			"vert":      env("VERT_URL", ""),
		},
	}
	for _, id := range strings.Split(os.Getenv("DISABLED_TOOLS"), ",") {
		if id = strings.ToLower(strings.TrimSpace(id)); id != "" {
			c.disabled[id] = true
		}
	}
	return c
}

// ---- tools on the dashboard ----

type tool struct {
	ID    string
	Name  string
	Desc  string
	Kind  string // what it is best at, shown as a small tag
	Path  string // served under this path on the main port
	Port  string // or on its own port (filled in from config)
	URL   string // or at this full URL (OMNITOOLS_URL / VERT_URL)
	Heavy bool   // a server process that can be switched off
}

var allTools = []tool{
	{ID: "it-tools", Name: "IT-Tools", Kind: "Developer", Path: "/it-tools/",
		Desc: "Handy developer tools: hashes, UUIDs, JSON, JWT, cron, network and more."},
	{ID: "x-tools", Name: "xtools", Kind: "Everyday", Path: "/x-tools/",
		Desc: "Everyday and developer tools, from image cropping to ID photos."},
	{ID: "cyberchef", Name: "CyberChef", Kind: "Data", Path: "/cyberchef/",
		Desc: "Encode, decode, encrypt and analyse data with chained recipes."},
	{ID: "omnitools", Name: "OmniTools", Kind: "Everyday",
		Desc: "Quick tools for images, PDFs, video, text, lists and numbers."},
	{ID: "vert", Name: "VERT", Kind: "Converter",
		Desc: "Convert images, audio and documents in your browser, and video on this server."},
	{ID: "convertx", Name: "ConvertX", Kind: "Converter", Path: "/convertx/", Heavy: true,
		Desc: "Server-side converter for over a thousand file formats."},
	{ID: "bentopdf", Name: "BentoPDF", Kind: "PDF", Path: "/bentopdf/",
		Desc: "Private PDF toolkit that runs fully in your browser."},
	{ID: "stirling-pdf", Name: "Stirling-PDF", Kind: "PDF", Path: "/stirling-pdf/", Heavy: true,
		Desc: "Edit, merge, split, convert, sign and OCR PDFs on this server."},
}

func (c config) tools() []tool {
	var out []tool
	for _, t := range allTools {
		if c.disabled[t.ID] {
			continue
		}
		if t.Path == "" {
			t.Port = c.ports[t.ID]
			t.URL = c.urls[t.ID]
		}
		out = append(out, t)
	}
	return out
}

// ---- the one account ----

type account struct {
	Username string    `json:"username"`
	Hash     string    `json:"hash"`
	Created  time.Time `json:"created"`
}

type store struct {
	mu  sync.RWMutex
	dir string
	acc *account
	key []byte
}

func openStore(dir string) (*store, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	s := &store{dir: dir}
	keyFile := filepath.Join(dir, "session.key")
	key, err := os.ReadFile(keyFile)
	if err != nil || len(key) < 32 {
		key = make([]byte, 32)
		if _, err := rand.Read(key); err != nil {
			return nil, err
		}
		if err := writeFile(keyFile, key); err != nil {
			return nil, err
		}
		log.Printf("made a new session key (%s)", keyFile)
	}
	s.key = key
	b, err := os.ReadFile(filepath.Join(dir, "admin.json"))
	if err == nil {
		var a account
		if err := json.Unmarshal(b, &a); err != nil {
			return nil, err
		}
		s.acc = &a
	} else if !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	return s, nil
}

func writeFile(path string, b []byte) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func (s *store) get() *account {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.acc
}

func (s *store) save(a *account) error {
	b, err := json.MarshalIndent(a, "", "  ")
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := writeFile(filepath.Join(s.dir, "admin.json"), b); err != nil {
		return err
	}
	s.acc = a
	return nil
}

// ---- sessions: user|expiry|signature, signed with the session key and
// ---- the password hash, so a new password signs everyone out ----

func (s *store) sign(user string, exp int64, hash string) string {
	m := hmac.New(sha256.New, s.key)
	m.Write([]byte(user + "|" + strconv.FormatInt(exp, 10) + "|" + hash))
	return hex.EncodeToString(m.Sum(nil))
}

func (s *store) newToken(a *account, days int) (string, time.Time) {
	exp := time.Now().Add(time.Duration(days) * 24 * time.Hour)
	raw := a.Username + "|" + strconv.FormatInt(exp.Unix(), 10) + "|" + s.sign(a.Username, exp.Unix(), a.Hash)
	return base64.RawURLEncoding.EncodeToString([]byte(raw)), exp
}

func (s *store) valid(r *http.Request) bool {
	a := s.get()
	if a == nil {
		return false
	}
	c, err := r.Cookie(cookieName)
	if err != nil {
		return false
	}
	raw, err := base64.RawURLEncoding.DecodeString(c.Value)
	if err != nil {
		return false
	}
	parts := strings.Split(string(raw), "|")
	if len(parts) != 3 || parts[0] != a.Username {
		return false
	}
	exp, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil || time.Now().Unix() > exp {
		return false
	}
	want := s.sign(a.Username, exp, a.Hash)
	return hmac.Equal([]byte(want), []byte(parts[2]))
}

// ---- failed-login limit: 10 tries per address per 15 minutes ----

type limiter struct {
	mu    sync.Mutex
	fails map[string][]time.Time
}

const (
	maxFails   = 10
	failWindow = 15 * time.Minute
)

func (l *limiter) recent(ip string) []time.Time {
	var keep []time.Time
	for _, t := range l.fails[ip] {
		if time.Since(t) < failWindow {
			keep = append(keep, t)
		}
	}
	l.fails[ip] = keep
	return keep
}

func (l *limiter) blocked(ip string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.recent(ip)) >= maxFails
}

func (l *limiter) fail(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.fails[ip] = append(l.recent(ip), time.Now())
}

func (l *limiter) clear(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	delete(l.fails, ip)
}

// ---- server ----

type server struct {
	cfg   config
	st    *store
	lim   *limiter
	pages map[string]*template.Template
}

type page struct {
	HTTPS    bool // the page was opened over https (show the "trust" hint)
	Title    string
	Error    string
	Notice   string
	Next     string
	Username string
	Tools    []tool
	Off      []tool
}

func (s *server) render(w http.ResponseWriter, r *http.Request, name string, p page) {
	p.HTTPS = r.Header.Get("X-Forwarded-Proto") == "https"
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Frame-Options", "DENY")
	if err := s.pages[name].ExecuteTemplate(w, "layout", p); err != nil {
		log.Printf("render %s: %v", name, err)
	}
}

func clientIP(r *http.Request) string {
	if ip := r.Header.Get("X-Real-IP"); ip != "" {
		return ip
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func hostOnly(h string) string {
	if host, _, err := net.SplitHostPort(h); err == nil {
		return host
	}
	return h
}

// safeNext keeps a redirect on this site: a local path, or a full URL on the
// same host name (any port, for the tools that have their own port).
func safeNext(r *http.Request, next string) string {
	if next == "" {
		return "/"
	}
	if strings.HasPrefix(next, "/") && !strings.HasPrefix(next, "//") && !strings.HasPrefix(next, "/\\") {
		return next
	}
	u, err := url.Parse(next)
	if err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Hostname() != "" &&
		strings.EqualFold(u.Hostname(), hostOnly(r.Host)) {
		return next
	}
	return "/"
}

// sameOrigin refuses form posts that another site made the browser send.
func sameOrigin(r *http.Request) bool {
	for _, h := range []string{"Origin", "Referer"} {
		v := r.Header.Get(h)
		if v == "" || v == "null" {
			continue
		}
		u, err := url.Parse(v)
		if err != nil {
			return false
		}
		return strings.EqualFold(u.Hostname(), hostOnly(r.Host))
	}
	return true
}

func (s *server) setSession(w http.ResponseWriter, r *http.Request, a *account) {
	tok, exp := s.st.newToken(a, s.cfg.sessionDays)
	http.SetCookie(w, &http.Cookie{
		Name:     cookieName,
		Value:    tok,
		Path:     "/",
		Expires:  exp,
		HttpOnly: true,
		SameSite: http.SameSiteLaxMode,
		Secure:   r.Header.Get("X-Forwarded-Proto") == "https",
	})
}

// handleTLSAsk answers Caddy's on-demand question "may I make a local
// certificate for this name?". The certificates come from IceTools' own
// local authority, so any sensible host name or IP is fine.
func (s *server) handleTLSAsk(w http.ResponseWriter, r *http.Request) {
	d := r.URL.Query().Get("domain")
	if d == "" || len(d) > 253 || strings.ContainsAny(d, " /\\@?#") {
		http.Error(w, "no", http.StatusForbidden)
		return
	}
	w.WriteHeader(http.StatusOK)
}

// handleCA hands out the public root certificate of IceTools' local
// authority, so devices can trust it (no login: it is public).
func (s *server) handleCA(w http.ResponseWriter, r *http.Request) {
	b, err := os.ReadFile(s.cfg.caFile)
	if err != nil {
		http.Error(w, "HTTPS is off, or the certificate is not made yet. Try again in a minute.", http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "application/x-x509-ca-cert")
	w.Header().Set("Content-Disposition", `attachment; filename="IceTools-root-CA.crt"`)
	w.Header().Set("Cache-Control", "no-store")
	w.Write(b)
}

func (s *server) handleTrust(w http.ResponseWriter, r *http.Request) {
	p := page{Title: "Trust IceTools on your devices"}
	if a := s.st.get(); a != nil && s.st.valid(r) {
		p.Username = a.Username
	}
	s.render(w, r, "trust", p)
}

func (s *server) handleAuth(w http.ResponseWriter, r *http.Request) {
	if s.st.valid(r) {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	w.WriteHeader(http.StatusUnauthorized)
}

func (s *server) handleSetup(w http.ResponseWriter, r *http.Request) {
	if s.st.get() != nil {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	p := page{Title: "Create your account"}
	if r.Method == http.MethodPost {
		if !sameOrigin(r) {
			http.Error(w, "bad origin", http.StatusForbidden)
			return
		}
		user := strings.TrimSpace(r.FormValue("username"))
		pw := r.FormValue("password")
		switch {
		case user == "" || len(user) > 64 || strings.ContainsAny(user, "|\r\n"):
			p.Error = "Pick a user name (up to 64 characters)."
		case len(pw) < 8:
			p.Error = "The password needs 8 or more characters."
		case len(pw) > 72:
			p.Error = "The password can be at most 72 characters."
		case pw != r.FormValue("confirm"):
			p.Error = "The two passwords are not the same."
		default:
			hash, err := bcrypt.GenerateFromPassword([]byte(pw), 12)
			if err != nil {
				http.Error(w, "could not save the password", http.StatusInternalServerError)
				return
			}
			a := &account{Username: user, Hash: string(hash), Created: time.Now().UTC()}
			// Only the first request may create the account.
			if s.st.get() != nil {
				http.Redirect(w, r, "/login", http.StatusSeeOther)
				return
			}
			if err := s.st.save(a); err != nil {
				log.Printf("saving the account: %v", err)
				http.Error(w, "could not save the account", http.StatusInternalServerError)
				return
			}
			log.Printf("account %q created", user)
			s.setSession(w, r, a)
			http.Redirect(w, r, "/", http.StatusSeeOther)
			return
		}
		p.Username = user
	}
	s.render(w, r, "setup", p)
}

func (s *server) handleLogin(w http.ResponseWriter, r *http.Request) {
	if s.st.get() == nil {
		http.Redirect(w, r, "/setup", http.StatusSeeOther)
		return
	}
	next := safeNext(r, r.FormValue("next"))
	if r.Method == http.MethodGet && s.st.valid(r) {
		http.Redirect(w, r, next, http.StatusSeeOther)
		return
	}
	p := page{Title: "Sign in", Next: next}
	if r.Method == http.MethodPost {
		if !sameOrigin(r) {
			http.Error(w, "bad origin", http.StatusForbidden)
			return
		}
		ip := clientIP(r)
		if s.lim.blocked(ip) {
			p.Error = "Too many wrong passwords. Wait 15 minutes and try again."
			w.WriteHeader(http.StatusTooManyRequests)
			s.render(w, r, "login", p)
			return
		}
		a := s.st.get()
		user := strings.TrimSpace(r.FormValue("username"))
		err := bcrypt.CompareHashAndPassword([]byte(a.Hash), []byte(r.FormValue("password")))
		if user == a.Username && err == nil {
			s.lim.clear(ip)
			s.setSession(w, r, a)
			http.Redirect(w, r, next, http.StatusSeeOther)
			return
		}
		s.lim.fail(ip)
		log.Printf("failed sign-in from %s", ip)
		p.Error = "Wrong user name or password."
		p.Username = user
	}
	s.render(w, r, "login", p)
}

func (s *server) handleLogout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !sameOrigin(r) {
		http.Error(w, "use the Sign out button", http.StatusMethodNotAllowed)
		return
	}
	http.SetCookie(w, &http.Cookie{Name: cookieName, Value: "", Path: "/", MaxAge: -1, HttpOnly: true, SameSite: http.SameSiteLaxMode})
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

func (s *server) handleAccount(w http.ResponseWriter, r *http.Request) {
	if !s.st.valid(r) {
		http.Redirect(w, r, "/login?next=/account", http.StatusSeeOther)
		return
	}
	a := s.st.get()
	p := page{Title: "Account", Username: a.Username}
	if r.Method == http.MethodPost {
		if !sameOrigin(r) {
			http.Error(w, "bad origin", http.StatusForbidden)
			return
		}
		pw := r.FormValue("new")
		switch {
		case bcrypt.CompareHashAndPassword([]byte(a.Hash), []byte(r.FormValue("current"))) != nil:
			p.Error = "Your current password is wrong."
		case len(pw) < 8:
			p.Error = "The new password needs 8 or more characters."
		case len(pw) > 72:
			p.Error = "The new password can be at most 72 characters."
		case pw != r.FormValue("confirm"):
			p.Error = "The two new passwords are not the same."
		default:
			hash, err := bcrypt.GenerateFromPassword([]byte(pw), 12)
			if err != nil {
				http.Error(w, "could not save the password", http.StatusInternalServerError)
				return
			}
			na := &account{Username: a.Username, Hash: string(hash), Created: a.Created}
			if err := s.st.save(na); err != nil {
				http.Error(w, "could not save the password", http.StatusInternalServerError)
				return
			}
			log.Printf("password changed; other sessions are signed out")
			s.setSession(w, r, na)
			p.Notice = "Password changed. Other devices have been signed out."
		}
	}
	s.render(w, r, "account", p)
}

func (s *server) handleHome(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	if s.st.get() == nil {
		http.Redirect(w, r, "/setup", http.StatusSeeOther)
		return
	}
	if !s.st.valid(r) {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	p := page{Title: "IceTools", Username: s.st.get().Username, Tools: s.cfg.tools()}
	for _, t := range allTools {
		if s.cfg.disabled[t.ID] {
			p.Off = append(p.Off, t)
		}
	}
	s.render(w, r, "dashboard", p)
}

func main() {
	log.SetFlags(0)
	log.SetPrefix("[gateway] ")
	cfg := loadConfig()

	if v := strings.ToLower(os.Getenv("ICETOOLS_RESET_ADMIN")); v == "true" || v == "1" || v == "yes" {
		if err := os.Remove(filepath.Join(cfg.dataDir, "admin.json")); err == nil {
			log.Printf("ICETOOLS_RESET_ADMIN is set: the account was removed. Open the page to make a new one, then remove ICETOOLS_RESET_ADMIN.")
		}
	}

	st, err := openStore(cfg.dataDir)
	if err != nil {
		log.Fatalf("data folder %s: %v", cfg.dataDir, err)
	}
	if st.get() == nil {
		log.Printf("no account yet: the first visit shows the 'create your account' page")
	}

	funcs := template.FuncMap{"lower": strings.ToLower}
	pages := map[string]*template.Template{}
	for _, name := range []string{"setup", "login", "dashboard", "account", "trust"} {
		pages[name] = template.Must(template.New("").Funcs(funcs).ParseFS(templateFS, "templates/layout.html", "templates/"+name+".html"))
	}
	s := &server{cfg: cfg, st: st, lim: &limiter{fails: map[string][]time.Time{}}, pages: pages}

	static, _ := fs.Sub(staticFS, "static")
	mux := http.NewServeMux()
	mux.Handle("/_icetools/", http.StripPrefix("/_icetools/", http.FileServer(http.FS(static))))
	mux.HandleFunc("/auth", s.handleAuth)
	mux.HandleFunc("/tls-ask", s.handleTLSAsk)
	mux.HandleFunc("/ca.crt", s.handleCA)
	mux.HandleFunc("/trust", s.handleTrust)
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("/setup", s.handleSetup)
	mux.HandleFunc("/login", s.handleLogin)
	mux.HandleFunc("/logout", s.handleLogout)
	mux.HandleFunc("/account", s.handleAccount)
	mux.HandleFunc("/", s.handleHome)

	log.Printf("listening on %s", cfg.listen)
	srv := &http.Server{Addr: cfg.listen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(srv.ListenAndServe())
}
