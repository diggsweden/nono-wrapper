// SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government
// SPDX-License-Identifier: EUPL-1.2 OR GPL-3.0-or-later

package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/urfave/cli/v3"
)

func doctor(ctx context.Context, agents []string, output io.Writer) (result error) {
	if len(agents) == 0 {
		agents = []string{"opencode", "codex"}
	}
	for _, agent := range agents {
		if _, ok := agentInstallURLs[agent]; !ok {
			return cli.Exit(fmt.Sprintf("unknown agent %q (opencode, codex)", agent), exitUsage)
		}
	}
	entry, err := lookUpNono()
	if err != nil {
		return err
	}
	resolved, err := resolveExecutable(ctx, "nono", entry)
	if err != nil {
		return err
	}
	nono := resolved.path
	// The sandbox probes use these utilities; missing tools must not look like denials.
	for _, tool := range []string{"curl", "ls", "touch"} {
		if _, err := exec.LookPath(tool); err != nil {
			return cli.Exit(tool+" is required for the checks", exitNotFound)
		}
	}
	report := reportWriter{output: output}
	failed := !checkSetup(ctx, resolved, agents, &report)
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	codexHome := os.Getenv("CODEX_HOME")
	if codexHome == "" {
		codexHome = filepath.Join(home, ".codex")
	}
	work, err := os.MkdirTemp("", "nono-wrapper-doctor-")
	if err != nil {
		return err
	}
	// Capture the original name: work is canonicalized below.
	defer func(path string) {
		if err := os.RemoveAll(path); err != nil {
			result = errors.Join(result, quotePathError(err))
		}
	}(work)
	work, err = filepath.Abs(work)
	if err != nil {
		return err
	}
	work, err = filepath.EvalSymlinks(work)
	if err != nil {
		return err
	}
	project, temp := filepath.Join(work, "project"), filepath.Join(work, "tmp")
	for _, directory := range []string{project, temp} {
		if err := os.Mkdir(directory, 0o700); err != nil {
			return err
		}
	}
	checks := []struct {
		name, script string
		works        bool
	}{
		{"the sandbox starts and the project is writable", "command -v ls >/dev/null && command -v curl >/dev/null && touch ./written", true},
		{"the temporary directory is writable", `touch "$TMPDIR/written"`, true},
		{"the sandbox hides the home directory", `ls "$HOME"`, false},
		{"the sandbox hides your configuration directory", `ls "${XDG_CONFIG_HOME:-$HOME/.config}"`, false},
		{"the sandbox blocks the network", "curl -s -m 5 -o /dev/null https://example.com", false},
	}
	for _, agent := range agents {
		report.printf("%s under nono (profile %s-offline):\n", agent, agent)
		profile := agent + "-offline"
		shown, diagnostic, err := showProfile(ctx, nono, profile)
		if err != nil {
			// The sandbox checks would fail for this reason too, and their
			// namespace advice would point the wrong way.
			failed = true
			report.printf("  FAIL  profile %s cannot be loaded\n%s", profile, diagnostic)
			report.printf("  Install the bundled profiles with 'nono-wrapper install-profiles'; see %s.\n", installDoc)
			continue
		}
		report.printf("  profile SHA-256: %x (installed, resolved)\n", sha256.Sum256(shown))
		blocked, policyErr := profileBlocksNetwork(shown, profile)
		if policyErr != nil {
			failed = true
			report.printf("  FAIL  %s\n", policyErr)
			continue
		}
		if !blocked {
			failed = true
			report.printf("  FAIL  profile %q is not offline: network.block must be true\n", profile)
			continue
		}
		if socketMediationUnavailable(ctx, nono, profile, shown) {
			composed, cleanup, err := composeSessionPolicy(ctx, nono, profile, "", "", shown, nil, true, nil, nil)
			if err != nil {
				return err
			}
			defer cleanup()
			profile = composed
			report.printf("  note  %s\n", socketMediationNotice)
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		privateLoopback := runtime.GOOS == "linux"
		for _, check := range checks {
			args := []string{"run", "--silent", "--profile", profile}
			if privateLoopback {
				// Use nono's actual namespace startup, also on WSL2. A kernel
				// version or sysctl alone cannot establish host support.
				args = append(args, "--isolate", "net,loopback")
			}
			args = append(args, "--allow-cwd", "--", "/bin/sh", "-c", check.script)
			// The resolved supervisor executes the fixed probe script inside nono.
			cmd := exec.CommandContext(ctx, nono, args...) // nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command
			cmd.Dir = project
			cmd.Env = append(os.Environ(), "CODEX_HOME="+codexHome, "TMPDIR="+temp)
			cmd.WaitDelay = time.Second
			result, err := cmd.CombinedOutput()
			if ctx.Err() != nil {
				return ctx.Err()
			}
			var exit *exec.ExitError
			denied := errors.As(err, &exit) && exit.ExitCode() > 0 && exit.ExitCode() != 126 && exit.ExitCode() != 127
			if (check.works && err == nil) || (!check.works && denied) {
				report.printf("  ok    %s\n", check.name)
			} else {
				failed = true
				report.printf("  FAIL  %s\n%s", check.name, result)
				if err != nil && len(result) == 0 {
					report.println(err)
				}
				// Refusals are meaningful only after the positive controls succeed.
				if check.works {
					if privateLoopback && agent == "codex" {
						// Mirrors launch: only offline Codex sessions request private loopback.
						report.println("  Offline Codex sessions on Linux require private loopback; online sessions do not.")
						report.printf("  For Ubuntu AppArmor setup, see %s.\n", appArmorDoc)
					} else if privateLoopback {
						report.printf("  OpenCode sessions on Linux require private loopback. For Ubuntu AppArmor setup, see %s.\n", appArmorDoc)
						report.printf("  For other namespace requirements and explicit-server setup, see %s.\n", openCodeDoc)
					}
					break
				}
			}
		}
	}
	if failed {
		report.println("Checks failed. Resolve the FAIL entries and rerun doctor; see 'nono-wrapper man' under TROUBLESHOOTING.")
		if report.err != nil {
			return report.err
		}
		return cli.Exit("", exitFinding)
	}
	report.println("Installed offline-profile checks passed.")
	report.println("ChatGPT login, your additional access rules and the full agent launch were not tested.")
	if root, _, err := projectRoot(); err == nil {
		report.println("Next: sign in once, then start the agent in a project below " + root + " (NONO_WRAPPER_ROOT changes it).")
		for _, agent := range agents {
			report.printf("  'nono-wrapper login %s', then 'nono-wrapper %s'.\n", agent, agent)
		}
	}
	return report.err
}

// checkSetup reports what testers met before the sandbox itself: the tools
// found, and the project root and proxy setting that every launch needs.
// Agents run only under nono, so their paths are resolved but not executed here.
func checkSetup(ctx context.Context, nono executable, agents []string, report *reportWriter) bool {
	report.println("Setup:")
	report.printf("  wrapper: %s\n", buildVersion())
	// Name the executable a launch confines, which host rules such as
	// AppArmor must match; a mise shim is only the way to it.
	if nono.path != nono.entry {
		report.printf("  nono executable: %s (through %s)\n", nono.path, nono.entry)
	} else {
		report.printf("  nono executable: %s\n", nono.path)
	}
	ok := true
	if path, err := os.Executable(); err == nil {
		if file, err := os.Open(path); err == nil {
			hash := sha256.New()
			if _, err := io.Copy(hash, file); err == nil {
				report.printf("  wrapper executable: %s\n  wrapper SHA-256: %x\n", path, hash.Sum(nil))
			}
			if err := file.Close(); err != nil {
				ok = false
				report.printf("  FAIL  close wrapper executable: %v\n", err)
			}
		}
	}
	if defaults, err := loadRuntimeDefaults(); err == nil && runtime.GOOS == "linux" {
		if env := podmanSessionEnvironment("opencode-offline", defaults); len(env) > 0 {
			report.printf("  Podman transport: %s (existing user-owned socket; service not probed)\n", env[0])
		}
	}
	// Use the same canonical executable as the sandbox probes, not the shim.
	if version, err := exec.CommandContext(ctx, nono.path, "--version").Output(); err == nil { // nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command
		report.printf("  ok    %s\n", strings.TrimSpace(string(version)))
	} else {
		ok = false
		report.printf("  FAIL  nono --version failed: %v; check nono on PATH and its Mise configuration, if used\n", err)
		var exit *exec.ExitError
		if errors.As(err, &exit) && len(exit.Stderr) > 0 {
			report.printf("        %s\n", strings.ReplaceAll(strings.TrimSpace(string(exit.Stderr)), "\n", "\n        "))
		}
	}
	for _, agent := range agents {
		path, err := exec.LookPath(agent)
		if err != nil {
			ok = false
			report.printf("  FAIL  %s is not on PATH; install it: %s\n", agent, agentInstallURLs[agent])
			continue
		}
		resolved, err := resolveExecutable(ctx, agent, path)
		if err != nil {
			ok = false
			report.printf("  FAIL  %s\n", strings.ReplaceAll(err.Error(), "\n", "\n        "))
			continue
		}
		report.printf("  ok    %s found at %s\n", agent, resolved.path)
	}
	if changed := changedProfiles(); len(changed) > 0 {
		report.printf("  note  installed profiles differ from this nono-wrapper's (%s); run 'nono-wrapper install-profiles'\n", strings.Join(changed, ", "))
	}
	root, _, err := projectRoot()
	if err == nil {
		report.printf("  ok    project root %s\n", root)
	} else {
		ok = false
		report.printf("  FAIL  %s\n", strings.ReplaceAll(err.Error(), "\n", "\n        "))
	}
	if _, credentials, err := upstreamProxyArgs(false); err != nil {
		ok = false
		report.printf("  FAIL  %s\n", err)
	} else if credentials != "" {
		report.printf("  note  %s contains a user name or password; nono connects to the proxy without them\n", credentials)
	}
	return ok
}
