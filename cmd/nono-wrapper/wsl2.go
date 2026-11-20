// SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government
// SPDX-License-Identifier: EUPL-1.2 OR GPL-3.0-or-later

package main

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"strings"
	"time"
)

const socketMediationNotice = "WSL2: Unix-socket filtering is disabled for compatibility (https://github.com/microsoft/WSL/issues/9548). Local services using Unix sockets may be accessible with your user's permissions."

// nono refuses linux.af_unix_mediation = "pathname" on WSL2 instead of
// starting without it, so the wrapper drops the setting from its own profiles
// there. Profiles from elsewhere keep nono's refusal.
func socketMediationUnavailable(ctx context.Context, nono, profile string, shown []byte) bool {
	return bundledProfile(profile) && mediatesSockets(shown) && wsl2Host(ctx, nono)
}

func mediatesSockets(shown []byte) bool {
	var resolved struct {
		Linux struct {
			Mode string `json:"af_unix_mediation"`
		} `json:"linux"`
	}
	return json.Unmarshal(shown, &resolved) == nil && resolved.Linux.Mode == "pathname"
}

// nono's own detection decides, so mediation is never dropped on a host where
// nono would enforce it. The local hints only spare other hosts the extra call;
// a failed or unrecognised check keeps mediation and nono's own error.
func wsl2Host(ctx context.Context, nono string) bool {
	if !wsl2Hint() {
		return false
	}
	// Ask the resolved supervisor with fixed arguments, not a fresh PATH lookup.
	check := exec.CommandContext(ctx, nono, "setup", "--check-only") // nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command
	check.WaitDelay = time.Second
	report, err := check.Output()
	return err == nil && strings.Contains(string(report), "WSL2 environment detected")
}

func wsl2Hint() bool {
	if os.Getenv("WSL_DISTRO_NAME") != "" || os.Getenv("WSL_INTEROP") != "" {
		return true
	}
	if _, err := os.Stat("/proc/sys/fs/binfmt_misc/WSLInterop"); err == nil {
		return true
	}
	version, _ := os.ReadFile("/proc/version")
	return strings.Contains(strings.ToLower(string(version)), "microsoft")
}
