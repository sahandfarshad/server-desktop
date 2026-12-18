package main

import (
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"errors"
	"fmt"
	"net"
	osexec "os/exec"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

//go:embed remote.sh
var remoteScript string

// Job is one running or finished action on a server, with its live log.
type Job struct {
	echo   func(string) // also print each line (CLI install)
	mu     sync.Mutex
	Action string
	Arg    string // e.g. the backup file for ff-restore
	Lines  []string
	Done   bool
	OK     bool
}

func (j *Job) add(s string) {
	if j.echo != nil {
		j.echo(s)
	}
	j.mu.Lock()
	j.Lines = append(j.Lines, s)
	if len(j.Lines) > 5000 {
		j.Lines = j.Lines[len(j.Lines)-5000:]
	}
	j.mu.Unlock()
}

func (j *Job) snapshot(from int) ([]string, int, bool, bool) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if from < 0 || from > len(j.Lines) {
		from = 0
	}
	return append([]string(nil), j.Lines[from:]...), len(j.Lines), j.Done, j.OK
}

type Runner struct {
	st   *Store
	mu   sync.Mutex
	jobs map[string]*Job
}

func NewRunner(st *Store) *Runner { return &Runner{st: st, jobs: map[string]*Job{}} }

func (r *Runner) Job(id string) *Job {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.jobs[id]
}

// Actions remote.sh understands. Only install reinstalls the desktop; the
// Firefox actions never touch it, and nothing runs on a server by itself
// (updating the panel only replaces the panel binary).
var actions = map[string]bool{"install": true, "status": true, "restart": true, "uninstall": true,
	"ff-repair": true, "ff-backup": true, "ff-list": true, "ff-restore": true, "settings": true}

// backupRe matches the backup file names remote.sh writes (firefox-USER-YYYYmmdd-HHMMSS[-tag].tar.gz).
var backupRe = regexp.MustCompile(`^firefox-[a-z_][a-z0-9_-]{2,31}-[0-9]{8}-[0-9]{6}(-[a-z]+)?\.tar\.gz$`)

// discChoices are the offered "end disconnected sessions after" values in hours.
// 0 = never (default). Nothing short: a dropped connection must always come back
// to the same desktop and the same Firefox.
var discChoices = []int{0, 6, 12, 24, 48, 72}

func validDisc(h int) bool { return slices.Contains(discChoices, h) }

func validArg(action, arg string) error {
	if !actions[action] {
		return errors.New("unknown action")
	}
	if action == "ff-restore" {
		if !backupRe.MatchString(arg) {
			return errors.New("invalid backup name")
		}
	} else if arg != "" {
		return errors.New("this action takes no argument")
	}
	return nil
}

// Start runs action on server id in the background (see actions).
func (r *Runner) Start(id, action, arg string) error {
	if err := validArg(action, arg); err != nil {
		return err
	}
	sv := r.st.Server(id)
	if sv == nil {
		return errors.New("server not found")
	}
	r.mu.Lock()
	if j := r.jobs[id]; j != nil && !j.Done {
		r.mu.Unlock()
		return errors.New("another action is still running on this server")
	}
	j := &Job{Action: action, Arg: arg}
	r.jobs[id] = j
	r.mu.Unlock()
	if action == "install" {
		sv.Status, sv.LastError = "installing", ""
		_ = r.st.SaveServer(sv)
	}
	go r.run(sv, j)
	return nil
}

func (r *Runner) run(sv *Server, j *Job) {
	j.add(fmt.Sprintf("▶ %s on %s (%s) — %s", j.Action, sv.Name, sv.Host, time.Now().Format("2006-01-02 15:04:05")))
	err := r.exec(sv, j)
	if j.Action == "ff-repair" && err == nil {
		if s := r.st.Server(sv.ID); s != nil && !s.Firefox {
			s.Firefox = true
			_ = r.st.SaveServer(s)
		}
	}
	if j.Action == "install" || j.Action == "uninstall" {
		if s := r.st.Server(sv.ID); s != nil {
			sv = s
		}
		switch {
		case err != nil:
			sv.Status, sv.LastError = "failed", err.Error()
		case j.Action == "install":
			sv.Status, sv.LastError = "installed", ""
		default:
			sv.Status, sv.LastError = "removed", ""
		}
		sv.Updated = time.Now().Format("2006-01-02 15:04")
		_ = r.st.SaveServer(sv)
	}
	j.mu.Lock()
	j.Done, j.OK = true, err == nil
	j.mu.Unlock()
	if err != nil {
		j.add("✖ " + err.Error())
	} else {
		j.add("✔ done")
	}
}

// RunSync runs action on server id in the foreground, printing the log.
func (r *Runner) RunSync(id, action, arg string, echo func(string)) error {
	if err := validArg(action, arg); err != nil {
		return err
	}
	sv := r.st.Server(id)
	if sv == nil {
		return errors.New("server not found")
	}
	j := &Job{Action: action, Arg: arg, echo: echo}
	if action == "install" {
		sv.Status, sv.LastError = "installing", ""
		_ = r.st.SaveServer(sv)
	}
	r.run(sv, j)
	if !j.OK {
		return errors.New("failed")
	}
	return nil
}

// Backup is one Firefox profile backup on a server.
type Backup struct{ Name, Size, Date string }

// Backups lists the Firefox profile backups of the desktop user (newest first).
// It runs ff-list directly, without taking the server's job slot.
func (r *Runner) Backups(id string) ([]Backup, error) {
	sv := r.st.Server(id)
	if sv == nil {
		return nil, errors.New("server not found")
	}
	j := &Job{Action: "ff-list"}
	err := r.exec(sv, j)
	lines, _, _, _ := j.snapshot(0)
	if err != nil {
		// a script failure says "see the log above": show the script's last line instead
		if n := len(lines); n > 0 && strings.Contains(err.Error(), "log above") {
			return nil, errors.New(lines[n-1])
		}
		return nil, err
	}
	return parseBackups(lines), nil
}

func parseBackups(lines []string) []Backup {
	out := []Backup{}
	for _, l := range lines {
		f := strings.Split(l, "|")
		if len(f) == 4 && f[0] == "BACKUP" && backupRe.MatchString(f[1]) {
			out = append(out, Backup{Name: f[1], Size: f[2], Date: f[3]})
		}
	}
	return out
}

func (r *Runner) script(sv *Server, j *Job) string {
	env := map[string]string{
		"SD_ACTION":     j.Action,
		"SD_ARG":        j.Arg,
		"SD_DISC_HOURS": strconv.Itoa(sv.DiscHours),
		"SD_USER":       sv.DeskUser,
		"SD_PASS":       r.st.Decrypt(sv.DeskPass),
		"SD_PORT":       strconv.Itoa(sv.RDPPort),
		"SD_FIREFOX":    b01(sv.Firefox),
		"SD_SUDO":       b01(sv.Sudo),
	}
	var head strings.Builder
	for k, v := range env {
		head.WriteString("export " + k + "='" + strings.ReplaceAll(v, "'", `'\''`) + "'\n")
	}
	return head.String() + remoteScript
}

func (r *Runner) execLocal(sv *Server, j *Job) error {
	j.add("Running on this server …")
	c := osexec.Command("bash", "-s")
	c.Stdin = strings.NewReader(r.script(sv, j)) // secrets via stdin, never argv
	pr := &lineWriter{fn: j.add}
	c.Stdout, c.Stderr = pr, pr
	err := c.Run()
	pr.flush()
	var ee *osexec.ExitError
	if errors.As(err, &ee) {
		return fmt.Errorf("step failed (exit %d); see the log above", ee.ExitCode())
	}
	return err
}

func (r *Runner) exec(sv *Server, j *Job) error {
	if sv.Local {
		return r.execLocal(sv, j)
	}
	pass := r.st.Decrypt(sv.SSHPass)
	auth := []ssh.AuthMethod{
		ssh.Password(pass),
		ssh.KeyboardInteractive(func(_, _ string, qs []string, _ []bool) ([]string, error) {
			a := make([]string, len(qs))
			for i := range a {
				a[i] = pass
			}
			return a, nil
		}),
	}
	var newKey string
	cfg := &ssh.ClientConfig{
		User: sv.SSHUser,
		Auth: auth,
		HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
			h := sha256.Sum256(k.Marshal())
			fp := "SHA256:" + base64.RawStdEncoding.EncodeToString(h[:])
			if sv.HostKey != "" && sv.HostKey != fp {
				return fmt.Errorf("SSH host key changed (expected %s, got %s); if you reinstalled the server, edit it and clear the host key", sv.HostKey, fp)
			}
			newKey = fp
			return nil
		},
		Timeout: 20 * time.Second,
	}
	addr := net.JoinHostPort(sv.Host, strconv.Itoa(sv.SSHPort))
	j.add("Connecting to " + addr + " …")
	cl, err := ssh.Dial("tcp", addr, cfg)
	if err != nil {
		return fmt.Errorf("SSH connection failed: %v", err)
	}
	defer cl.Close()
	if sv.HostKey == "" && newKey != "" {
		sv.HostKey = newKey
		if s := r.st.Server(sv.ID); s != nil {
			s.HostKey = newKey
			_ = r.st.SaveServer(s)
		}
	}
	j.add("Connected. Host key " + newKey)
	sess, err := cl.NewSession()
	if err != nil {
		return err
	}
	defer sess.Close()
	// Secrets go through stdin, never the command line.
	sess.Stdin = strings.NewReader(r.script(sv, j))
	pr := &lineWriter{fn: j.add}
	sess.Stdout, sess.Stderr = pr, pr
	cmd := "bash -s"
	if sv.SSHUser != "root" {
		cmd = "sudo -n bash -s"
	}
	err = sess.Run(cmd)
	pr.flush()
	if err != nil {
		var ee *ssh.ExitError
		if errors.As(err, &ee) {
			return fmt.Errorf("remote step failed (exit %d); see the log above", ee.ExitStatus())
		}
		return err
	}
	return nil
}

type lineWriter struct {
	mu  sync.Mutex
	buf []byte
	fn  func(string)
}

func (w *lineWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.buf = append(w.buf, p...)
	for {
		i := strings.IndexAny(string(w.buf), "\n\r")
		if i < 0 {
			break
		}
		if l := strings.TrimRight(string(w.buf[:i]), " "); l != "" {
			w.fn(l)
		}
		w.buf = w.buf[i+1:]
	}
	return len(p), nil
}

func (w *lineWriter) flush() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if len(w.buf) > 0 {
		w.fn(string(w.buf))
		w.buf = nil
	}
}

func b01(b bool) string {
	if b {
		return "1"
	}
	return "0"
}
