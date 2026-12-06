#!/usr/bin/env bash
# install.sh against a local stand-in for Valar's hosted copies of the latest release (tests/serve.py on
# $PORT, fixtures from tests/prepare.sh in $FIX): served from there when it verifies, and the GitHub
# release on every failure. Each case installs into a throwaway HOME.
set -uo pipefail
FIX="$1"; PORT="$2"
TAG="$(cat "$FIX/TAG")"
URL="http://127.0.0.1:$PORT"
fail=0

run() { # run <name> <expect version> <expect source: hosted|github> <env...>
  local name="$1" want="$2" src="$3"; shift 3
  local h out got
  h="$(mktemp -d)"
  out="$(env HOME="$h" SHELL=/bin/sh VALAR_PREFIX="$h/bin" "$@" sh "$FIX/install.sh" 2>&1)"
  # In the throwaway HOME too: valar logs every run to ~/.valar, the developer's own on a local run.
  got="$(HOME="$h" "$h/bin/valar" --version 2>/dev/null | awk '{print $NF}')"
  local ok=1
  [ "$got" = "$want" ] || ok=0
  case "$out" in *"Downloading valar for "*) ;; *) ok=0 ;; esac
  case "$out" in *"✓ Checksum verified"*) ;; *) ok=0 ;; esac
  printf '%s\n' "$out" | grep -qxF '✓ Installed valar' || ok=0
  if printf '%s\n' "$out" | grep -qE '^==> valar .* installed$'; then ok=0; fi
  case "$out" in *"sha256: OK"*|*"cosign: skipped"*|*"run:  source"*) ok=0 ;; esac
  case "$src" in
    hosted) case "$out" in *"(GitHub)"*) ok=0 ;; esac ;;
    github) case "$out" in *"(GitHub)"*) ;; *) ok=0 ;; esac ;;
  esac
  if [ "$ok" = 1 ]; then echo "ok    $name ($got from $src)"; else echo "FAIL  $name: got '$got', want '$want' from $src"; echo "$out" | sed 's/^/      /'; fail=1; fi
  rm -rf "$h"
}

run "latest from the hosted copy"              "$TAG" hosted VALAR_DOWNLOAD_URL="$URL/good/latest"
run "pinned to the latest: hosted copy"        "$TAG" hosted VALAR_DOWNLOAD_URL="$URL/good/latest" VALAR_VERSION="$TAG"
run "a binary that does not verify: GitHub"     "$TAG" github VALAR_DOWNLOAD_URL="$URL/bad/latest"
run "a missing binary: GitHub"                  "$TAG" github VALAR_DOWNLOAD_URL="$URL/nobin/latest"
run "host unreachable: GitHub"                  "$TAG" github VALAR_DOWNLOAD_URL="http://127.0.0.1:1/latest"
run "first host unreachable: the second"        "$TAG" hosted VALAR_DOWNLOAD_URL="http://127.0.0.1:1/latest $URL/good/latest"
run "first host does not verify: the second"    "$TAG" hosted VALAR_DOWNLOAD_URL="$URL/bad/latest $URL/good/latest"
run "both hosts fail: GitHub"                   "$TAG" github VALAR_DOWNLOAD_URL="http://127.0.0.1:1/latest $URL/nobin/latest"
run "VALAR_DOWNLOAD_URL=github"                 "$TAG" github VALAR_DOWNLOAD_URL=github
older="$(gh release list --repo valarhq/valar-code-cli --limit 2 --json tagName --jq '.[1].tagName')"
run "pinned to an older release: GitHub"        "$older" github VALAR_DOWNLOAD_URL="$URL/good/latest" VALAR_VERSION="$older"

# As root (an MDM policy) the default is /usr/local/bin, and no shell profile is touched. CI only:
# it writes /usr/local/bin.
if [ -n "${CI:-}" ] && sudo -n true 2>/dev/null; then
  h="$(mktemp -d)"
  out="$(sudo env HOME="$h" SHELL=/bin/zsh VALAR_DOWNLOAD_URL="$URL/good/latest" sh "$FIX/install.sh" 2>&1 </dev/null)"
  got="$(/usr/local/bin/valar --version 2>/dev/null | awk '{print $NF}')"
  if [ "$got" = "$TAG" ] && [ -z "$(sudo ls -A "$h")" ]; then
    echo "ok    as root: /usr/local/bin, no shell profile"
  else
    echo "FAIL  as root: got '$got' in /usr/local/bin, home holds '$(sudo ls -A "$h")'"; echo "$out" | sed 's/^/      /'; fail=1
  fi
  sudo rm -rf "$h" /usr/local/bin/valar
fi

# The hand-over to `valar setup`, against the stub. "tty" runs the installer as `curl … | sh` runs
# it at a terminal: its output a terminal, its input the piped script.
STUB="$URL/stub/latest"
TERMINAL='import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))'
setup_case() { # setup_case <name> <tty|log> <want exit> <want setup args, or - for none> <want in output> <env...>
  local name="$1" mode="$2" want_code="$3" want_args="$4" want_out="$5"; shift 5
  local h out code got ok=1
  h="$(mktemp -d)"; mkdir "$h/tmp"
  if [ "$mode" = tty ]; then
    out="$(env HOME="$h" SHELL=/bin/sh TMPDIR="$h/tmp" VALAR_PREFIX="$h/bin" VALAR_DOWNLOAD_URL="$STUB" STUB_LOG="$h/setup.log" "$@" \
      python3 -c "$TERMINAL" sh -c 'cat "$1" | sh' sh "$FIX/install.sh" 2>&1)"
  else
    out="$(env HOME="$h" SHELL=/bin/sh TMPDIR="$h/tmp" VALAR_PREFIX="$h/bin" VALAR_DOWNLOAD_URL="$STUB" STUB_LOG="$h/setup.log" "$@" \
      sh "$FIX/install.sh" 2>&1 </dev/null)"
  fi
  code=$?
  got="$(sed -n 's/^args: //p' "$h/setup.log" 2>/dev/null)"
  [ -n "$got" ] || got="-"
  [ "$code" = "$want_code" ] || ok=0
  [ "$got" = "$want_args" ] || ok=0
  case "$out" in *"$want_out"*) ;; *) ok=0 ;; esac
  if [ "$got" != "-" ] && ! grep -qx 'stdin: terminal' "$h/setup.log"; then ok=0; fi
  [ -z "$(ls -A "$h/tmp")" ] || ok=0 # no download folder left behind
  if [ "$ok" = 1 ]; then echo "ok    $name"; else echo "FAIL  $name: exit $code (want $want_code), setup '$got' (want '$want_args') $(grep stdin "$h/setup.log" 2>/dev/null), want '$want_out' in:"; echo "$out" | sed 's/^/      /'; fail=1; fi
  rm -rf "$h"
}

setup_case "at a terminal: valar setup, on the terminal"  tty 0 "setup --no-upgrade" "Installed"
setup_case "pinned at a terminal: --no-upgrade"           tty 0 "setup --no-upgrade" "Installed"  VALAR_VERSION=valar-cli-v0.0.0-stub
setup_case "valar setup fails: the installer exits 1"     tty 1 "setup --no-upgrade" "Installed"  STUB_SETUP_EXIT=1
setup_case "VALAR_NO_SETUP=1: installs only"              tty 0 "-"                  "next: valar setup" VALAR_NO_SETUP=1
setup_case "output to a log: installs only"               log 0 "-"                  "next: valar setup"
setup_case "a release without setup: as before"          tty 0 "-"                  "next: valar help" STUB_NO_SETUP=1

# No SHELL (a Docker RUN of `curl | sh`) or no HOME, against the stub: the install still ends well,
# and prints the line that puts valar on PATH. A known SHELL prints none, as before, and neither does
# a PATH that already holds the install folder. dash is sh on Debian and Ubuntu, where SHELL stays
# unset. bash sets SHELL itself when it is unset, so under bash only the outcome is checked.
path_case() { # path_case <name> <sh> <HOME: yes|no> <folder on PATH: yes|no> <want exit> <want PATH line: yes|no|any> <want profile under HOME, - for none, any> <env...>
  local name="$1" shell="$2" with_home="$3" on_path="$4" want_code="$5" want_line="$6" want_rc="$7"; shift 7
  local h out code ok=1 home_env path_env line
  h="$(mktemp -d)"; mkdir "$h/home" "$h/tmp"
  if [ "$with_home" = yes ]; then home_env="HOME=$h/home"; else home_env="-u HOME"; fi
  path_env="$PATH"; [ "$on_path" = yes ] && path_env="$h/bin:$PATH"
  # shellcheck disable=SC2086 # home_env is one assignment or one -u option
  out="$(env -u SHELL $home_env PATH="$path_env" TMPDIR="$h/tmp" VALAR_PREFIX="$h/bin" VALAR_DOWNLOAD_URL="$STUB" VALAR_NO_SETUP=1 "$@" \
    "$shell" "$FIX/install.sh" 2>&1 </dev/null)"
  code=$?
  line="export PATH=\"$h/bin:\$PATH\""
  [ "$code" = "$want_code" ] || ok=0
  case "$out" in *"parameter not set"*|*"unbound variable"*) ok=0 ;; esac
  if [ "$want_code" = 0 ]; then
    printf '%s\n' "$out" | grep -qxF '✓ Installed valar' || ok=0
    [ "$(HOME="$h/home" "$h/bin/valar" --version 2>/dev/null)" = "valar valar-cli-v0.0.0-stub" ] || ok=0
  else
    case "$out" in *"HOME is not set"*) ;; *) ok=0 ;; esac
    case "$out" in *"Downloading valar"*) ok=0 ;; esac # refused before any download
    [ ! -e "$h/bin" ] || ok=0
  fi
  case "$want_line" in
    yes) printf '%s\n' "$out" | grep -qF "      $line" || ok=0 ;;
    no) case "$out" in *"is not on PATH"*) ok=0 ;; esac ;;
  esac
  case "$want_rc" in
    any) ;;
    -) [ -z "$(ls -A "$h/home")" ] || ok=0 ;;
    *) grep -qxF "$line" "$h/home/$want_rc" 2>/dev/null || ok=0 ;;
  esac
  if [ "$ok" = 1 ]; then echo "ok    $name"; else echo "FAIL  $name: exit $code (want $want_code), HOME holds '$(cd "$h/home" && find . -type f | tr '\n' ' ')', output:"; echo "$out" | sed 's/^/      /'; fail=1; fi
  rm -rf "$h"
}

if command -v dash >/dev/null 2>&1; then
  path_case "dash, no SHELL: ~/.profile and the PATH line"             dash yes no  0 yes .profile
  path_case "dash, no SHELL, the folder already on PATH: no line"      dash yes yes 0 no  .profile
  path_case "dash, SHELL=/bin/zsh: ~/.zshrc and no line, as before"     dash yes no  0 no  .zshrc SHELL=/bin/zsh
  path_case "dash, no SHELL or HOME: no profile, the PATH line"        dash no  no  0 yes -
  path_case "dash, no HOME and no VALAR_PREFIX: refused"               dash no  no  1 no  -  VALAR_PREFIX=
else
  echo "FAIL  dash is not installed: the no-SHELL cases need it"; fail=1
fi
path_case "bash, no SHELL: installs"                                   bash yes no  0 any any
path_case "bash, no SHELL or HOME: no profile, the PATH line"          bash no  no  0 yes -
path_case "bash, no HOME and no VALAR_PREFIX: refused"                 bash no  no  1 no  -  VALAR_PREFIX=
path_case "sh, no SHELL: installs"                                     sh   yes no  0 any any

# As root with nothing in the environment but PATH: /usr/local/bin, no profile, no PATH line. CI only:
# it writes /usr/local/bin.
if [ -n "${CI:-}" ] && sudo -n true 2>/dev/null; then
  out="$(sudo env -i PATH="$PATH" VALAR_DOWNLOAD_URL="$STUB" sh "$FIX/install.sh" 2>&1 </dev/null)"
  code=$?
  got="$(/usr/local/bin/valar --version 2>/dev/null)"
  if [ "$code" = 0 ] && [ "$got" = "valar valar-cli-v0.0.0-stub" ] && ! printf '%s\n' "$out" | grep -q 'is not on PATH'; then
    echo "ok    as root with no SHELL or HOME: /usr/local/bin"
  else
    echo "FAIL  as root with no SHELL or HOME: exit $code, got '$got'"; echo "$out" | sed 's/^/      /'; fail=1
  fi
  sudo rm -f /usr/local/bin/valar
fi

exit "$fail"
