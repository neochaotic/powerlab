package service

import (
	"bufio"
	"os"
	"strings"

	"github.com/neochaotic/powerlab/backend/common/utils/logger"
	"go.uber.org/zap"
)

// appArmorProfilesPath lists the profiles loaded in the kernel, one per
// line as "<name> (<mode>)". It only exists when AppArmor is enabled.
const appArmorProfilesPath = "/sys/kernel/security/apparmor/profiles"

// appArmorProfileLoaded reports whether the named AppArmor profile is
// loaded on this host. Swappable in tests.
var appArmorProfileLoaded = func(name string) bool {
	return profileListed(appArmorProfilesPath, name)
}

// profileListed reports whether path, in the kernel's profiles-list
// format, lists a profile called name. A missing file means AppArmor
// is not enabled, so nothing is loaded.
func profileListed(path, name string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()

	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := scanner.Text()
		if i := strings.LastIndex(line, " ("); i >= 0 {
			line = line[:i]
		}
		if line == name {
			return true
		}
	}
	return false
}

// appArmorProfileFromSecurityOpt returns the profile name of an
// "apparmor=<name>" or "apparmor:<name>" security option, or "" when
// opt is not an AppArmor option.
func appArmorProfileFromSecurityOpt(opt string) string {
	for _, prefix := range []string{"apparmor=", "apparmor:"} {
		if strings.HasPrefix(opt, prefix) {
			return strings.TrimPrefix(opt, prefix)
		}
	}
	return ""
}

// dropUnavailableAppArmorProfiles removes security_opt entries that
// name an AppArmor profile which is not loaded on this host.
//
// Catalog apps may ask for a PowerLab-shipped profile (for example
// powerlab-homeassistant, which the installer loads when AppArmor is
// enabled, ADR-0051). Docker refuses to start a container whose named
// profile is missing, so on hosts without AppArmor, or where the
// profile was not loaded, the option is dropped and Docker falls back
// to its default confinement. "unconfined" is never dropped: it does
// not depend on a loaded profile.
func dropUnavailableAppArmorProfiles(app *ComposeApp) {
	for name, svc := range app.Services {
		if len(svc.SecurityOpt) == 0 {
			continue
		}
		kept := make([]string, 0, len(svc.SecurityOpt))
		for _, opt := range svc.SecurityOpt {
			profile := appArmorProfileFromSecurityOpt(opt)
			if profile == "" || profile == "unconfined" || appArmorProfileLoaded(profile) {
				kept = append(kept, opt)
				continue
			}
			logger.Info("AppArmor profile not loaded on this host; using Docker's default confinement",
				zap.String("app", app.Name), zap.String("service", name), zap.String("profile", profile))
		}
		if len(kept) == 0 {
			kept = nil
		}
		svc.SecurityOpt = kept
		app.Services[name] = svc
	}
}
