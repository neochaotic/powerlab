package service

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/compose-spec/compose-go/v2/types"
	"gotest.tools/v3/assert"
)

func appWithSecurityOpt(opts ...string) *ComposeApp {
	return &ComposeApp{
		Name: "homeassistant",
		Services: types.Services{
			"homeassistant": types.ServiceConfig{
				Name:        "homeassistant",
				Image:       "ghcr.io/home-assistant/home-assistant:2026.12.3",
				SecurityOpt: opts,
			},
		},
	}
}

func withLoadedProfiles(t *testing.T, loaded ...string) {
	t.Helper()
	orig := appArmorProfileLoaded
	t.Cleanup(func() { appArmorProfileLoaded = orig })
	appArmorProfileLoaded = func(name string) bool {
		for _, l := range loaded {
			if l == name {
				return true
			}
		}
		return false
	}
}

func TestDropUnavailableAppArmorProfiles_KeepsLoadedProfile(t *testing.T) {
	withLoadedProfiles(t, "powerlab-homeassistant")
	app := appWithSecurityOpt("apparmor=powerlab-homeassistant")
	dropUnavailableAppArmorProfiles(app)
	assert.DeepEqual(t, app.Services["homeassistant"].SecurityOpt, []string{"apparmor=powerlab-homeassistant"})
}

func TestDropUnavailableAppArmorProfiles_DropsMissingProfile(t *testing.T) {
	withLoadedProfiles(t) // no AppArmor, or profile not installed
	app := appWithSecurityOpt("apparmor:powerlab-homeassistant")
	dropUnavailableAppArmorProfiles(app)
	assert.Assert(t, app.Services["homeassistant"].SecurityOpt == nil)
}

func TestDropUnavailableAppArmorProfiles_KeepsOtherOptions(t *testing.T) {
	withLoadedProfiles(t)
	app := appWithSecurityOpt("no-new-privileges:true", "apparmor=powerlab-homeassistant", "apparmor=unconfined")
	dropUnavailableAppArmorProfiles(app)
	assert.DeepEqual(t, app.Services["homeassistant"].SecurityOpt, []string{"no-new-privileges:true", "apparmor=unconfined"})
}

func TestDropUnavailableAppArmorProfiles_NoSecurityOpt(t *testing.T) {
	withLoadedProfiles(t)
	app := appWithSecurityOpt()
	dropUnavailableAppArmorProfiles(app)
	assert.Assert(t, app.Services["homeassistant"].SecurityOpt == nil)
}

func TestAppArmorProfileLoaded_ParsesKernelList(t *testing.T) {
	// The real reader parses "<name> (<mode>)" lines; exercise it on a
	// temp file shaped like /sys/kernel/security/apparmor/profiles.
	dir := t.TempDir()
	path := filepath.Join(dir, "profiles")
	assert.NilError(t, os.WriteFile(path, []byte("docker-default (enforce)\npowerlab-homeassistant (enforce)\n/usr/bin/man (complain)\n"), 0o600))
	assert.Assert(t, profileListed(path, "powerlab-homeassistant"))
	assert.Assert(t, profileListed(path, "/usr/bin/man"))
	assert.Assert(t, !profileListed(path, "powerlab"))
	assert.Assert(t, !profileListed(filepath.Join(dir, "missing"), "docker-default"))
}

// "Fork as Custom App" starts from GET /v2/app_management/compose/{id},
// which re-reads the installed docker-compose.yml and renders it with
// GenerateYAMLFromComposeApp. The fork must keep the AppArmor option,
// or Bluetooth would break for anyone who forks to add a USB stick.
func TestGenerateYAMLFromComposeApp_KeepsAppArmorSecurityOpt(t *testing.T) {
	path := filepath.Join(t.TempDir(), "docker-compose.yml")
	assert.NilError(t, os.WriteFile(path, []byte(`name: homeassistant
services:
  homeassistant:
    image: ghcr.io/home-assistant/home-assistant:2026.12.3
    network_mode: host
    security_opt:
      - apparmor=powerlab-homeassistant
`), 0o600))
	app, err := LoadComposeAppFromConfigFile("homeassistant", path)
	assert.NilError(t, err)
	out, err := GenerateYAMLFromComposeApp(*app)
	assert.NilError(t, err)
	assert.Assert(t, strings.Contains(string(out), "apparmor=powerlab-homeassistant"), string(out))
}
