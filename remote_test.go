package main

import (
	"strings"
	"testing"
)

func TestValidArg(t *testing.T) {
	ok := []struct{ a, arg string }{
		{"install", ""}, {"status", ""}, {"ff-repair", ""}, {"ff-backup", ""}, {"settings", ""},
		{"ff-restore", "firefox-sahand-20261218-213000.tar.gz"},
		{"ff-restore", "firefox-my-user-20261218-213000-auto.tar.gz"},
	}
	for _, c := range ok {
		if err := validArg(c.a, c.arg); err != nil {
			t.Errorf("%s %q: %v", c.a, c.arg, err)
		}
	}
	bad := []struct{ a, arg string }{
		{"rm", ""}, {"install", "x"}, {"ff-restore", ""},
		{"ff-restore", "../etc/shadow"}, {"ff-restore", "firefox-sahand-20261218-213000.tar.gz/../../x"},
		{"ff-restore", "firefox-sahand-2026121-213000.tar.gz"}, {"ff-restore", "firefox-Root-20261218-213000.tar.gz"},
		{"ff-restore", "firefox-sahand-20261218-213000.tar.gz\n"},
	}
	for _, c := range bad {
		if validArg(c.a, c.arg) == nil {
			t.Errorf("%s %q accepted", c.a, c.arg)
		}
	}
}

func TestDiscChoices(t *testing.T) {
	for _, h := range []int{0, 6, 12, 24} {
		if !validDisc(h) {
			t.Errorf("%d rejected", h)
		}
	}
	for _, h := range []int{-1, 1, 2, 5, 1000} {
		if validDisc(h) {
			t.Errorf("%d accepted (short limits must not be offered)", h)
		}
	}
}

func TestParseBackups(t *testing.T) {
	got := parseBackups([]string{
		"==> x",
		"BACKUP|firefox-sahand-20261218-213000.tar.gz|48M|2026-12-18 21:30",
		"BACKUP|../evil|1K|now",
		"BACKUP|firefox-sahand-20261217-010000-auto.tar.gz|47M|2026-12-17 01:00",
	})
	if len(got) != 2 || got[0].Size != "48M" || got[1].Name != "firefox-sahand-20261217-010000-auto.tar.gz" {
		t.Fatalf("unexpected %+v", got)
	}
}

func TestScriptQuoting(t *testing.T) {
	st, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	r := NewRunner(st)
	sv := &Server{DeskUser: "desktop", DeskPass: st.Encrypt("it's $(reboot)"), RDPPort: 3390, DiscHours: 12}
	s := r.script(sv, &Job{Action: "ff-restore", Arg: "firefox-desktop-20261218-213000.tar.gz"})
	for _, want := range []string{
		`export SD_PASS='it'\''s $(reboot)'`,
		"export SD_DISC_HOURS='12'",
		"export SD_ACTION='ff-restore'",
		"export SD_ARG='firefox-desktop-20261218-213000.tar.gz'",
	} {
		if !strings.Contains(s, want) {
			t.Errorf("script lacks %s", want)
		}
	}
	if !strings.HasSuffix(s, remoteScript) {
		t.Error("script body missing")
	}
}

func TestLineWriter(t *testing.T) {
	var got []string
	w := &lineWriter{fn: func(s string) { got = append(got, s) }}
	w.Write([]byte("a\nb\r\nc"))
	w.flush()
	if strings.Join(got, ",") != "a,b,c" {
		t.Fatalf("got %q", got)
	}
}

// The update path must never run remote.sh: only these actions reinstall or change the desktop.
func TestUpdateDoesNotTouchDesktop(t *testing.T) {
	for a := range actions {
		if a == "update" {
			t.Fatal("remote.sh must not have an update action")
		}
	}
	if !strings.Contains(remoteScript, "ff-repair)") || !strings.Contains(remoteScript, "settings)") {
		t.Fatal("remote.sh lacks the new actions")
	}
}
