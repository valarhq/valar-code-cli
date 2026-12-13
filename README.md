# valar-code-cli

Public installer and release distribution for the **`valar`** CLI — the client-side
tool that routes Claude Code and Cursor through the Valar gateway
(`api.valarhq.ai`), changing only the base URL and key.

This repo holds the installers (`install.sh`, `install.ps1` for Windows) and the published release binaries.
The product source lives in a private repo; binaries are built there and published
here by a release workflow, signed with Sigstore/cosign.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/valarhq/valar-code-cli/main/install.sh | sh
```

Windows (PowerShell; installs `valar.exe` to `%USERPROFILE%\.local\bin` and adds it to your user PATH):

```powershell
irm https://raw.githubusercontent.com/valarhq/valar-code-cli/main/install.ps1 | iex
```

At a terminal, the installer then runs `valar setup`, which signs you in and turns on your tools. Set `VALAR_NO_SETUP=1` to install only.

Install system-wide, as from an MDM policy: run as root, the installer puts `valar` in
`/usr/local/valar/bin`, a folder only root can change, links `/usr/local/bin/valar` to it, and changes
no shell profile. It stops without writing anything if another account can change `/usr/local` or a
folder above it. Run `valar setup` as root by its full path, `/usr/local/valar/bin/valar`. On Windows, run as SYSTEM, it puts `valar.exe` in
`C:\Program Files\Valar` and adds that folder to the machine PATH; a `valar.exe` an earlier rollout
put on the machine PATH under Program Files is upgraded where it is instead. Then run `valar setup` as root or
SYSTEM with `VALAR_USER` naming the person to set up (on a Mac, the person at the screen when none is named).

```sh
curl -fsSL https://raw.githubusercontent.com/valarhq/valar-code-cli/main/install.sh | sudo sh
```

Audit-first (recommended for production — pin the script to an immutable commit
and read it before running):

```sh
curl -fsSL -o install.sh https://raw.githubusercontent.com/valarhq/valar-code-cli/<commit-sha>/install.sh
less install.sh
sh install.sh
```

## What it does

1. Detects OS (`darwin`/`linux`) and arch (`arm64`/`amd64`).
2. Resolves the latest version.
3. Downloads the matching binary + `checksums.txt` (+ cosign signature/bundle) from
   this repo's Releases.
4. **Verifies the binary's SHA256 against `checksums.txt`** — mandatory, fails closed.
5. If [`cosign`](https://github.com/sigstore/cosign) is installed, verifies the
   Sigstore signature on `checksums.txt` against the build workflow identity
   (provenance; see [SECURITY.md](SECURITY.md)). Skipped if `cosign` is absent.
6. Installs to `~/.local/bin/valar` (`/usr/local/valar/bin/valar` as root, linked from
   `/usr/local/bin/valar`; override with `--prefix`), **always overwriting**
   any existing copy in that prefix; re-run any time to upgrade. It warns if a
   different `valar` earlier on your `PATH` would shadow the new one.
7. Adds the install dir to `PATH` via your shell rc (`~/.zshrc` / `~/.bashrc` /
   `~/.bash_profile` / `~/.config/fish/config.fish` for fish, `~/.profile` for any other shell), idempotently.
   As root it changes no rc. With no `SHELL` set (a Docker build, CI) or no `HOME`, it also prints the line
   that puts the install dir on `PATH`.

Dependencies: `curl`, `sha256sum`, `uname`. `cosign` is optional.

## Supported platforms

| OS | Arch |
|----|------|
| macOS (darwin) | arm64, amd64 |
| Linux | arm64, amd64 |
| Windows | arm64, amd64 (`install.ps1`; releases with Windows assets only) |

## Verify a release manually

```sh
tag=valar-cli-v1.2.3
curl -fsSL -o checksums.txt     https://github.com/valarhq/valar-code-cli/releases/download/$tag/checksums.txt
curl -fsSL -o checksums.txt.sig https://github.com/valarhq/valar-code-cli/releases/download/$tag/checksums.txt.sig
curl -fsSL -o checksums.txt.bundle https://github.com/valarhq/valar-code-cli/releases/download/$tag/checksums.txt.bundle
cosign verify-blob \
  --certificate-identity "https://github.com/valarhq/valar-monorepo/.github/workflows/release-valar-code.yml@refs/tags/$tag" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
  --bundle checksums.txt.bundle checksums.txt
sha256sum -c checksums.txt   # check the binary you downloaded
```

See [SECURITY.md](SECURITY.md) for the full integrity + provenance story.
