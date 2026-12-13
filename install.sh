#!/bin/sh
# install.sh — install the valar CLI from https://github.com/valarhq/valar-code-cli
#
# Usage:
#   curl -fsSL https://app.valarhq.ai/cli/install.sh | sh
#   (or: curl -fsSL https://raw.githubusercontent.com/valarhq/valar-code-cli/main/install.sh | sh)
#
# Pin a version:
#   VALAR_VERSION=valar-cli-v1.2.3 sh -c "$(curl -fsSL https://app.valarhq.ai/cli/install.sh)"
#
# Where it downloads from: the latest release is served at https://api.valarhq.ai/cli/latest and
# https://app.valarhq.ai/cli/latest, tried in that order, with no per-IP rate limit, so a whole
# office behind one public IP can install at once. The API host comes first because a network
# that lets only Valar's API through still reaches it. Any failure on both (unreachable, or a file
# that does not verify) falls back to the GitHub release. A pinned older version comes from
# GitHub. VALAR_DOWNLOAD_URL=github skips both. Another value names the addresses to use instead,
# separated by spaces and tried in order.
#
# Audit-first (recommended for production):
#   curl -fsSL -o install.sh https://raw.githubusercontent.com/valarhq/valar-code-cli/<commit-sha>/install.sh
#   less install.sh && sh install.sh
#
# Install system-wide (the default as root, as from an MDM policy, which also leaves every shell
# profile alone):
#   sudo sh install.sh            (installs to /usr/local/valar/bin, linked from /usr/local/bin)
#
# Set up: at a terminal it then runs `valar setup --no-upgrade`, keeping the release it just
# installed. VALAR_NO_SETUP=1 installs only.
#
# Private-repo validation (until valar-code-cli is public):
#   GITHUB_TOKEN=<pat-with-read> sh install.sh
#
# Integrity: the binary's SHA256 is verified against checksums.txt (mandatory). If
# cosign is installed, checksums.txt's Sigstore signature is also verified against
# the valar-monorepo release workflow identity (optional, fails closed if present but
# invalid). See SECURITY.md.

set -eu

REPO="valarhq/valar-code-cli"
VERSION="${VALAR_VERSION:-}"
# As root (an MDM policy), the default is the machine layout: valar in /usr/local/valar/bin, a
# folder only root can change, as the macOS package installs it, and a link at /usr/local/bin/valar
# for every account's PATH. Root runs valar from there, so no other account may change the file or
# a folder above it, which `valar setup` run as root checks. Root's own home is no one's to run
# valar from.
MACHINE_DIR=/usr/local/valar
MACHINE_LINK=/usr/local/bin/valar
machine=""
if [ "$(id -u)" = 0 ]; then
  if [ -z "${VALAR_PREFIX:-}" ]; then machine=1; fi
  PREFIX="${VALAR_PREFIX:-$MACHINE_DIR/bin}"
else
  # Without HOME (a bare `env -i`) there is no default, so VALAR_PREFIX or --prefix names one.
  PREFIX="${VALAR_PREFIX:-${HOME:+$HOME/.local/bin}}"
fi
TOKEN="${GITHUB_TOKEN:-}"
HOSTED_LIST="${VALAR_DOWNLOAD_URL:-https://api.valarhq.ai/cli/latest https://app.valarhq.ai/cli/latest}"

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# ---- arg parsing (only --prefix / --help / --version) ----
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX="$2"; machine=""; shift 2 ;;
    --help|-h) usage 0 ;;
    *) echo "install.sh: unknown argument: $1" >&2; usage 1 ;;
  esac
done
if [ -z "$PREFIX" ]; then
  echo "install.sh: HOME is not set, so there is no default folder to install into. Set HOME, or VALAR_PREFIX to the folder." >&2
  exit 1
fi

# ---- the machine layout's folders (as root, no prefix) ----
# owner_mode <path>: the owner's uid and the permission bits, in octal, of the path itself, a link
# not followed. GNU stat first; BSD stat (macOS) takes -f.
owner_mode() { stat -c '%u %a' "$1" 2>/dev/null || stat -f '%u %Lp' "$1"; }
# root_only <path>: owned by root, and writable by root alone.
root_only() {
  # shellcheck disable=SC2046
  set -- "$1" $(owner_mode "$1")
  [ "${2:-}" = 0 ] && [ $(( 0${3:-2} & 022 )) -eq 0 ]
}
# refuse_unless_root_only <path>: exits, naming the folder, unless only root can change it.
refuse_unless_root_only() {
  root_only "$1" && return 0
  # shellcheck disable=SC2046
  set -- "$1" $(owner_mode "$1")
  echo "install.sh: $1 is not owned by root, or another account can change it (owner uid ${2:-?}, mode ${3:-?})." >&2
  echo "    valar installed as root lives under $MACHINE_DIR, and root runs it from there, so only root may change $1." >&2
  exit 1
}
# check_chain <path>: path and every folder above it. A link on the way is not judged by its own
# owner: the folder holding it decides who can replace it, and that folder is checked next.
check_chain() {
  _p="$1"
  while :; do
    [ -L "$_p" ] || refuse_unless_root_only "$_p"
    [ "$_p" = / ] && break
    _p="$(dirname "$_p")"
  done
}
if [ -n "$machine" ]; then
  # Checked before anything is downloaded or written: with /usr/local root's alone, no other
  # account can create, replace or link anything below it, so what follows acts only on what root
  # made. Both chains: /usr/local as written, whose folders hold any link on the way (ostree
  # systems link /usr/local to /var/usrlocal), and the folder it resolves to.
  _parent="$(dirname "$MACHINE_DIR")"
  check_chain "$_parent"
  check_chain "$(cd -P "$_parent" && pwd -P)"
fi

# ---- detect OS + arch ----
os="$(uname -s)"
case "$os" in
  Darwin) os="darwin" ;;
  Linux)  os="linux" ;;
  *) echo "install.sh: unsupported OS: $os (expected Darwin or Linux)" >&2; exit 1 ;;
esac
arch="$(uname -m)"
case "$arch" in
  arm64|aarch64) arch="arm64" ;;
  x86_64|amd64)  arch="amd64" ;;
  *) echo "install.sh: unsupported arch: $arch (expected arm64 or x86_64)" >&2; exit 1 ;;
esac
TARGET="valar-$os-$arch"

# ---- temp workspace ----
tmp="$(mktemp -d 2>/dev/null || mktemp -d -t valar)"
# A staging file left by a failed root install goes too.
stage=""
trap 'rm -rf "$tmp"; [ -z "$stage" ] || rm -f "$stage"' EXIT INT TERM

curl_auth() {
  if [ -n "$TOKEN" ]; then
    curl -fsSL -H "Authorization: Bearer $TOKEN" "$@"
  else
    curl -fsSL "$@"
  fi
}
# app.valarhq.ai never gets the GitHub token.
curl_hosted() { curl -fsSL "$@"; }

# macOS <= 15 ships shasum, not sha256sum (Apple added /sbin/sha256sum in macOS 26).
if command -v sha256sum >/dev/null 2>&1; then
  sha_c="sha256sum -c -"
elif command -v shasum >/dev/null 2>&1; then
  sha_c="shasum -a 256 -c -"
else
  echo "install.sh: need sha256sum or shasum to verify the download" >&2
  exit 1
fi

# fetch <base> <version> <get>: downloads checksums + binary (+ signature) from <base> with <get>
# (curl_hosted or curl_auth) into $tmp and verifies them. Returns non-zero, having said why, on any failure,
# so the caller can try the next source; nothing is installed until one source verifies.
fetch() {
  _base="$1"; _ver="$2"; _get="$3"
  rm -f "$tmp/checksums.txt" "$tmp/$TARGET" "$tmp/checksums.txt.sig" "$tmp/checksums.txt.bundle"
  $_get -o "$tmp/checksums.txt" "$_base/checksums.txt" || { echo "    could not download checksums.txt" >&2; return 1; }
  $_get -o "$tmp/$TARGET" "$_base/$TARGET" || { echo "    could not download $TARGET" >&2; return 1; }
  # Signature + bundle may not exist for older releases; download best-effort.
  $_get -o "$tmp/checksums.txt.sig"    "$_base/checksums.txt.sig"    2>/dev/null || :
  $_get -o "$tmp/checksums.txt.bundle" "$_base/checksums.txt.bundle" 2>/dev/null || :

  # ---- verify SHA256 (mandatory, fails closed) ----
  _line="$(grep "  $TARGET\$" "$tmp/checksums.txt" || true)"
  if [ -z "$_line" ]; then
    echo "    no checksum entry for $TARGET in checksums.txt" >&2
    return 1
  fi
  # stderr stays visible: a swallowed "command not found" reads as a checksum mismatch.
  if ! echo "$_line" | (cd "$tmp" && $sha_c) >/dev/null; then
    echo "    SHA256 verification FAILED for $TARGET" >&2
    return 1
  fi
  echo "✓ Checksum verified"

  # ---- verify cosign signature (optional) ----
  if command -v cosign >/dev/null 2>&1 \
     && [ -s "$tmp/checksums.txt.sig" ] && [ -s "$tmp/checksums.txt.bundle" ]; then
    _identity="https://github.com/valarhq/valar-monorepo/.github/workflows/release-valar-code.yml@refs/tags/$_ver"
    if cosign verify-blob \
          --certificate-identity "$_identity" \
          --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
          --bundle "$tmp/checksums.txt.bundle" \
          "$tmp/checksums.txt" >/dev/null 2>&1; then
      echo "✓ Provenance verified"
    else
      echo "    cosign signature verification FAILED" >&2
      return 1
    fi
  else
    : # no cosign: nothing to say; the checksum line already covers integrity
  fi
}

# ---- resolve version + download ----
# Valar's hosted copies first, in order: each release.json names the latest release. Used when no
# version is pinned, or when the pinned one is the latest. Anything else, or a failure on every
# hosted copy, is the GitHub release.
fetched=""
tried=""
pinned="$VERSION"
if [ "$HOSTED_LIST" != "github" ]; then
  for HOSTED in $HOSTED_LIST; do
    HOSTED="${HOSTED%/}"
    hosted_version="$(curl_hosted "$HOSTED/release.json" 2>/dev/null \
      | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1 || true)"
    if [ -n "$hosted_version" ] && { [ -z "$pinned" ] || [ "$pinned" = "$hosted_version" ]; }; then
      VERSION="$hosted_version"
      tried=1
      echo "Downloading valar for ${os}-${arch}…"
      if fetch "$HOSTED" "$VERSION" curl_hosted; then
        fetched=1
        break
      fi
    fi
  done
  if [ -z "$fetched" ]; then
    VERSION="$pinned"
    [ -z "$tried" ] || echo "==> falling back to the GitHub release"
  fi
fi
if [ -z "$fetched" ]; then
  if [ -z "$VERSION" ]; then
    api="https://api.github.com/repos/$REPO/releases/latest"
    VERSION="$(curl_auth "$api" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1 || true)"
  fi
  if [ -z "$VERSION" ]; then
    echo "install.sh: could not resolve a release version (set VALAR_VERSION or GITHUB_TOKEN)" >&2
    exit 1
  fi
  echo "Downloading valar for ${os}-${arch}… (GitHub)"
  fetch "https://github.com/$REPO/releases/download/$VERSION" "$VERSION" curl_auth \
    || { echo "install.sh: could not download and verify valar $VERSION" >&2; exit 1; }
fi

# ---- install (always overwrites $PREFIX/valar with the resolved version) ----
bin="$PREFIX/valar"
if [ -n "$machine" ]; then
  # Our two folders, real and root's alone. Anything else there (a link, a file, a folder another
  # account owns or can write) is renamed aside by its own name, which follows nothing, and the
  # folders are made fresh. mkdir -p would accept a link to a folder, and chown or chmod would act
  # on the link's target.
  real_root_dir() { [ -d "$1" ] && [ ! -L "$1" ] && root_only "$1"; }
  if [ -e "$MACHINE_DIR" ] || [ -L "$MACHINE_DIR" ]; then
    if ! real_root_dir "$MACHINE_DIR" \
       || { { [ -e "$MACHINE_DIR/bin" ] || [ -L "$MACHINE_DIR/bin" ]; } && ! real_root_dir "$MACHINE_DIR/bin"; }; then
      aside="$MACHINE_DIR.moved.$(date +%Y%m%d%H%M%S).$$"
      mv "$MACHINE_DIR" "$aside"
      echo "==> $MACHINE_DIR was not a folder only root can change; moved it aside to $aside"
    fi
  fi
  # Another install running at the same time may make a folder first: only root can, here.
  [ -d "$MACHINE_DIR" ] || mkdir -m 0755 "$MACHINE_DIR" 2>/dev/null || [ -d "$MACHINE_DIR" ]
  [ -d "$PREFIX" ] || mkdir -m 0755 "$PREFIX" 2>/dev/null || [ -d "$PREFIX" ]
  # Whatever the umask, every account can reach and run valar.
  chown 0 "$MACHINE_DIR" "$PREFIX"
  chmod 0755 "$MACHINE_DIR" "$PREFIX"
  # A folder there would take the new binary inside it, and valar would not run.
  if [ -d "$bin" ]; then
    echo "install.sh: $bin is a folder, not the valar binary. Remove it and run the installer again." >&2
    exit 1
  fi
  # By rename: macOS kills a binary overwritten in place, and a running copy keeps its file. The
  # staging file's name is this run's own, so two installs at once never publish each other's.
  stage="$(mktemp "$PREFIX/.valar.new.XXXXXX")"
  cp "$tmp/$TARGET" "$stage"
  chmod 0755 "$stage"
  mv -f "$stage" "$bin"
  # Every account's PATH finds /usr/local/bin first. ln -sfn replaces the name, an earlier root
  # install's own file included, and follows nothing there. Two installs at once can race on the
  # name: the one that loses finds the link the other made.
  mkdir -p "$(dirname "$MACHINE_LINK")"
  if ! ln -sfn "$bin" "$MACHINE_LINK" 2>/dev/null && ! [ "$MACHINE_LINK" -ef "$bin" ]; then
    echo "install.sh: could not link $MACHINE_LINK to $bin." >&2
    exit 1
  fi
else
  mkdir -p "$PREFIX"
  if [ -w "$PREFIX" ]; then
    install -m 0755 "$tmp/$TARGET" "$bin"
  else
    echo "==> $PREFIX is not writable; re-running install step with sudo"
    sudo install -m 0755 "$tmp/$TARGET" "$bin"
  fi
fi

# ---- PATH ----
# As root no profile is changed: root's is no user's, and /usr/local/bin, which holds the link, is
# on every user's PATH.
# Without SHELL (a Docker RUN, cron, CI) there is no login shell to go by, and without HOME no
# profile at all, so the line that puts valar on PATH is printed below as well.
path_hint=""
if [ "$(id -u)" != 0 ] && [ -z "${HOME:-}" ]; then
  path_hint=1
elif [ "$(id -u)" != 0 ]; then
[ -n "${SHELL:-}" ] || path_hint=1
# Pick the rc file AND the line syntax for the user's login shell. fish uses a
# different config location and its own PATH syntax (fish_add_path); the POSIX
# `export PATH=...` line is silently ignored by fish.
case "${SHELL:-}" in
  */fish)
    rc="$HOME/.config/fish/config.fish"
    line="fish_add_path $PREFIX" ;;
  */zsh)
    rc="$HOME/.zshrc"
    line="export PATH=\"$PREFIX:\$PATH\"" ;;
  */bash)
    if [ "$os" = "darwin" ]; then rc="$HOME/.bash_profile"; else rc="$HOME/.bashrc"; fi
    line="export PATH=\"$PREFIX:\$PATH\"" ;;
  *)
    rc="$HOME/.profile"
    line="export PATH=\"$PREFIX:\$PATH\"" ;;
esac
mkdir -p "$(dirname "$rc")"
if [ ! -f "$rc" ] || ! grep -qxF "$line" "$rc"; then
  printf '\n# Added by valar install.sh\n%s\n' "$line" >> "$rc"
fi
fi

# One line for the installation result.
echo "✓ Installed valar"

# ---- finish ----
echo
if ! "$bin" --version >/dev/null 2>&1; then
  echo "==> valar installed (run 'valar --version' from a new shell)"
fi

# Warn if a DIFFERENT valar earlier on PATH will shadow the one we just installed
# (the usual reason an install "doesn't take" — a stale copy in /usr/local/bin etc.).
# The machine layout's link names the same file.
found="$(command -v valar 2>/dev/null || true)"
if [ -n "$found" ] && [ "$found" != "$bin" ] && ! [ "$found" -ef "$bin" ]; then
  echo "    warning: another 'valar' is earlier on your PATH and will shadow this install:"
  echo "               $found"
  echo "             remove it, or ensure $PREFIX comes first on PATH."
fi
if [ -n "$path_hint" ]; then
  case ":${PATH:-}:" in
    *":$PREFIX:"*) ;;
    *)
      echo "    $PREFIX is not on PATH. To run valar by name, add it:"
      echo "      export PATH=\"$PREFIX:\$PATH\""
      echo "    In a Dockerfile: ENV PATH=\"$PREFIX:\$PATH\"" ;;
  esac
fi
# ---- set up ----
# A release without `valar setup` ends here, as before. The check sits in an `if`, where set -e lets
# it fail.
if ! "$bin" setup --help >/dev/null 2>&1; then
  echo "    next: valar help"
  exit 0
fi
if [ "${VALAR_NO_SETUP:-}" = 1 ] || [ ! -t 1 ]; then
  echo "    next: valar setup"
  exit 0
fi
echo
# The release just installed is the one to keep, so setup does not look for a newer one. The
# terminal is setup's input: piped from curl, this script's own input is the script itself.
code=0
"$bin" setup --no-upgrade </dev/tty || code=$?
exit "$code"
