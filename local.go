package main

// Desktop on the panel's own server: asked by the installer and menu item 10.

import (
	"errors"
	"fmt"
	"math/rand"
	"net"
	"slices"
	"strconv"
	"strings"
	"time"
)

func localServer(st *Store) *Server {
	list, _ := st.Servers()
	for _, s := range list {
		if s.Local {
			return s
		}
	}
	return nil
}

func rdpAddr(st *Store, s *Server) string {
	h := orStr(st.Cfg.PublicHost, "SERVER_IP")
	if strings.Contains(h, ":") {
		h = "[" + h + "]"
	}
	return h + ":" + strconv.Itoa(s.RDPPort)
}

// avoidPorts are well-known ports a random RDP port should never land on.
var avoidPorts = map[int]bool{3389: true, 5900: true, 5901: true, 8000: true, 8008: true, 8080: true, 8081: true,
	8443: true, 8888: true, 9000: true, 9090: true, 10000: true, 11211: true, 25565: true, 27017: true, 32400: true,
	50000: true, 51820: true}

// randomRDPPort picks a random high port (10000-59999) for Remote Desktop,
// skipping well-known ports and the ports in skip. When checkLocal is true it
// also has to be free on this machine. Never returns 3389.
func randomRDPPort(checkLocal bool, skip ...int) int {
	r := rand.New(rand.NewSource(time.Now().UnixNano()))
	for i := 0; i < 500; i++ {
		p := 10000 + r.Intn(50000)
		if avoidPorts[p] || slices.Contains(skip, p) || (checkLocal && !rdpPortFree(p)) {
			continue
		}
		return p
	}
	return 33890
}

func rdpPortFree(p int) bool {
	l, err := net.Listen("tcp", ":"+strconv.Itoa(p))
	if err != nil {
		return false
	}
	l.Close()
	return true
}

// localInstall asks for the desktop user, password, RDP port and Firefox,
// then installs IceWM + xrdp on this server in the foreground.
func localInstall(st *Store) {
	sv := localServer(st)
	fmt.Println()
	fmt.Println("  " + gold(cBold+"Remote Desktop on this server") + dim("  (IceWM + xrdp)"))
	fmt.Println()
	if sv == nil {
		sv = &Server{ID: randHex(10), Local: true, Host: "localhost", SSHPort: 22, SSHUser: "root", Status: "new",
			Name: localName(), RDPPort: randomRDPPort(true, st.Cfg.Port), DeskUser: "desktop", Firefox: true}
	} else {
		fmt.Println(dim("  Already set up; press Enter to keep each value."))
	}
	for {
		u := strings.ToLower(strings.TrimSpace(prompt("Desktop username", sv.DeskUser)))
		if userRe.MatchString(u) && !reserved[u] {
			sv.DeskUser = u
			break
		}
		fmt.Println("  " + cRed + "3-32 lowercase letters, digits, - or _ (not root)." + cReset)
	}
	for {
		q := "Desktop password (min 8)"
		if sv.DeskPass != "" {
			q += dim(" [Enter = keep]")
		}
		p := readSecret(q)
		if p == "" && sv.DeskPass != "" {
			break
		}
		if len(p) < 8 {
			fmt.Println("  " + cRed + "At least 8 characters." + cReset)
			continue
		}
		if readSecret("Repeat password") != p {
			fmt.Println("  " + cRed + "Passwords do not match." + cReset)
			continue
		}
		sv.DeskPass = st.Encrypt(p)
		break
	}
	for {
		p, err := strconv.Atoi(prompt("Remote Desktop port", strconv.Itoa(sv.RDPPort)))
		if err != nil || p < 1 || p > 65535 || p == st.Cfg.Port {
			fmt.Println("  " + cRed + "Invalid port." + cReset)
			continue
		}
		if p != sv.RDPPort || sv.Status != "installed" {
			if !rdpPortFree(p) {
				fmt.Printf("  %sPort %d is in use.%s\n", cRed, p, cReset)
				continue
			}
		}
		sv.RDPPort = p
		break
	}
	sv.Firefox = !strings.HasPrefix(strings.ToLower(prompt("Install Firefox too? (Y/n)", map[bool]string{true: "y", false: "n"}[sv.Firefox])), "n")
	if err := st.SaveServer(sv); err != nil {
		fmt.Println("  Save failed:", err)
		return
	}
	fmt.Println()
	err := NewRunner(st).RunSync(sv.ID, "install", "", logLine)
	fmt.Println()
	if err != nil {
		fmt.Println("  " + cRed + "Desktop install failed." + cReset + " Retry from the menu (sd) or the panel.")
		return
	}
	fmt.Println("  " + cGreen + "✔ Remote Desktop is ready" + cReset)
	fmt.Println("    Address:   " + bold(rdpAddr(st, sv)))
	fmt.Println("    Username:  " + sv.DeskUser)
	fmt.Println(dim("    Open the port in your provider's firewall if it has one."))
	fmt.Println()
}

func logLine(l string) { fmt.Println("  " + dim("│") + " " + l) }

// localAction runs a Firefox / settings action on this server from the menu.
func localAction(st *Store, action, arg string) error {
	sv := localServer(st)
	if sv == nil || sv.Status != "installed" {
		fmt.Println("  Remote Desktop is not installed on this server yet (menu 10).")
		return errors.New("not installed")
	}
	fmt.Println()
	err := NewRunner(st).RunSync(sv.ID, action, arg, logLine)
	fmt.Println()
	return err
}

func menuRepairFirefox(st *Store) {
	fmt.Println("  Repair Firefox: blocks the Ubuntu snap Firefox, removes the snap if present,")
	fmt.Println("  (re)installs Mozilla's Firefox, sets light defaults for small servers and")
	fmt.Println("  clears stale profile locks. A safety backup of the profile is made first.")
	fmt.Println("  " + cYel + "If Firefox is open in the desktop it is closed (tabs come back at the next start)." + cReset)
	fmt.Println(dim("  The desktop itself and your bookmarks, logins and cookies are not touched."))
	if !yes("Repair Firefox now?") {
		return
	}
	if localAction(st, "ff-repair", "") == nil {
		fmt.Println("  " + cGreen + "✔ Firefox repaired" + cReset)
	}
}

func menuBackupFirefox(st *Store) {
	fmt.Println(dim("  Firefox must be closed in the desktop. Saved to " + backupDir + " (root only, last 5 kept)."))
	if localAction(st, "ff-backup", "") == nil {
		fmt.Println("  " + cGreen + "✔ Backup done" + cReset)
	}
}

const backupDir = "/var/backups/server-desktop"

func menuRestoreFirefox(st *Store) {
	sv := localServer(st)
	if sv == nil || sv.Status != "installed" {
		fmt.Println("  Remote Desktop is not installed on this server yet (menu 10).")
		return
	}
	list, err := NewRunner(st).Backups(sv.ID)
	if err != nil {
		fmt.Println("  Could not list backups:", err)
		return
	}
	if len(list) == 0 {
		fmt.Println("  No Firefox backups yet (menu 12 makes one).")
		return
	}
	fmt.Println("  " + bold("Firefox backups of "+sv.DeskUser) + dim("  (newest first, in "+backupDir+")"))
	for i, b := range list {
		fmt.Printf("   %s%2d%s  %s  %s  %s\n", cGold, i+1, cReset, b.Date, dim(b.Size), dim(b.Name))
	}
	n, err := strconv.Atoi(prompt("Restore which one? (Enter = cancel)", ""))
	if err != nil || n < 1 || n > len(list) {
		fmt.Println("  Nothing restored.")
		return
	}
	fmt.Println(dim("  Firefox must be closed. The current profile is moved aside (kept next to it), not deleted."))
	if !yes("Restore " + list[n-1].Date + "?") {
		return
	}
	if localAction(st, "ff-restore", list[n-1].Name) == nil {
		fmt.Println("  " + cGreen + "✔ Restored" + cReset)
	}
}

func discLabel(h int) string {
	if h == 0 {
		return "never (default)"
	}
	return strconv.Itoa(h) + " h"
}

func menuDisconnected(st *Store) {
	sv := localServer(st)
	if sv == nil || sv.Status != "installed" {
		fmt.Println("  Remote Desktop is not installed on this server yet (menu 10).")
		return
	}
	fmt.Println("  End disconnected sessions — now: " + bold(discLabel(sv.DiscHours)))
	fmt.Println(dim("  Off by default. When on, a desktop with NO connection for the chosen time is"))
	fmt.Println(dim("  ended (Firefox is closed cleanly first). Short internet drops never end it:"))
	fmt.Println(dim("  reconnecting before the time resumes the same desktop and the same Firefox."))
	for i, h := range discChoices {
		fmt.Printf("   %s%d%s  %s\n", cGold, i, cReset, discLabel(h))
	}
	n, err := strconv.Atoi(prompt("Choose", ""))
	if err != nil || n < 0 || n >= len(discChoices) {
		fmt.Println("  Nothing changed.")
		return
	}
	sv.DiscHours = discChoices[n]
	if err := st.SaveServer(sv); err != nil {
		fmt.Println("  Save failed:", err)
		return
	}
	if localAction(st, "settings", "") == nil {
		fmt.Println("  " + cGreen + "✔ Saved: " + discLabel(sv.DiscHours) + cReset)
	}
}
