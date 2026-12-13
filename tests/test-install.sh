#!/usr/bin/env bash
# install.sh against a local stand-in for Valar's hosted copies of the latest release (tests/serve.py on
# $PORT, fixtures from tests/prepare.sh in $FIX): served from there when it verifies, and the GitHub
# release on every failure. Each case installs into a throwaway HOME.
set -uo pipefail
FIX="$1"; PORT="$2"
TAG="$(cat "$FIX/TAG")"
URL="http://127.0.0.1:$PORT"
fail=0

# The root cases (CI only) need /usr/local root's alone, as on a machine an MDM manages; a runner's
# may be its own account's. usrlocal_root makes it so, and usrlocal_restore puts it back.
owner_mode() { stat -c '%u %a' "$1" 2>/dev/null || stat -f '%u %Lp' "$1"; }
# The root cases write and delete under /usr/local, so they run only in CI with passwordless sudo,
# and only on a machine with no valar there of its own: they never delete an install they did not make.
root_cases=""
if [ -n "${CI:-}" ] && sudo -n true 2>/dev/null; then
  if [ -e /usr/local/valar ] || [ -L /usr/local/bin/valar ] || [ -e /usr/local/bin/valar ]; then
    echo "skip  root cases: this machine already has valar under /usr/local"
  else
    root_cases=1
  fi
fi
usrlocal_root() { usrlocal_was="$(owner_mode /usr/local)"; sudo chown 0 /usr/local && sudo chmod go-w /usr/local; }
usrlocal_restore() { sudo chown "${usrlocal_was% *}" /usr/local && sudo chmod "${usrlocal_was#* }" /usr/local; }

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

# As root (an MDM policy) the default is /usr/local/valar/bin, linked from /usr/local/bin, and no
# shell profile is touched. CI only: it writes /usr/local.
if [ -n "$root_cases" ]; then
  usrlocal_root
  h="$(mktemp -d)"
  out="$(sudo env HOME="$h" SHELL=/bin/zsh VALAR_DOWNLOAD_URL="$URL/good/latest" sh "$FIX/install.sh" 2>&1 </dev/null)"
  got="$(/usr/local/bin/valar --version 2>/dev/null | awk '{print $NF}')"
  if [ "$got" = "$TAG" ] && [ -z "$(sudo ls -A "$h")" ] && [ /usr/local/bin/valar -ef /usr/local/valar/bin/valar ]; then
    echo "ok    as root: /usr/local/valar/bin, linked from /usr/local/bin, no shell profile"
  else
    echo "FAIL  as root: got '$got' through /usr/local/bin, home holds '$(sudo ls -A "$h")'"; echo "$out" | sed 's/^/      /'; fail=1
  fi
  sudo rm -rf "$h" /usr/local/bin/valar /usr/local/valar
  usrlocal_restore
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

# As root with nothing in the environment but PATH: the machine layout, no profile, no PATH line. CI
# only: it writes /usr/local.
if [ -n "$root_cases" ]; then
  usrlocal_root
  out="$(sudo env -i PATH="$PATH" VALAR_DOWNLOAD_URL="$STUB" sh "$FIX/install.sh" 2>&1 </dev/null)"
  code=$?
  got="$(/usr/local/bin/valar --version 2>/dev/null)"
  if [ "$code" = 0 ] && [ "$got" = "valar valar-cli-v0.0.0-stub" ] && ! printf '%s\n' "$out" | grep -q 'is not on PATH'; then
    echo "ok    as root with no SHELL or HOME: the machine layout"
  else
    echo "FAIL  as root with no SHELL or HOME: exit $code, got '$got'"; echo "$out" | sed 's/^/      /'; fail=1
  fi
  sudo rm -rf /usr/local/bin/valar /usr/local/valar
  usrlocal_restore
fi

# The machine layout as root, against the stub. CI only: it changes /usr/local and its owner, and
# puts both back. Each case starts with no /usr/local/valar and no /usr/local/bin/valar.
if [ -n "$root_cases" ]; then
  usrlocal_root
  clean() { sudo rm -rf /usr/local/valar /usr/local/bin/valar /usr/local/valar-victim; }
  machine_install() { # machine_install <env...>: the installer as root, VALAR_NO_SETUP=1; sets out and code
    out="$(sudo env -i PATH="$PATH" VALAR_DOWNLOAD_URL="$STUB" VALAR_NO_SETUP=1 "$@" sh "$FIX/install.sh" 2>&1 </dev/null)"
    code=$?
  }
  machine_ok() { # machine_ok: the layout is in place and the runner's own account runs valar through the link
    [ "$code" = 0 ] \
      && [ "$(owner_mode /usr/local/valar)" = "0 755" ] && [ ! -L /usr/local/valar ] \
      && [ "$(owner_mode /usr/local/valar/bin)" = "0 755" ] && [ ! -L /usr/local/valar/bin ] \
      && [ -L /usr/local/bin/valar ] && [ /usr/local/bin/valar -ef /usr/local/valar/bin/valar ] \
      && [ "$(/usr/local/bin/valar --version 2>/dev/null)" = "valar valar-cli-v0.0.0-stub" ]
  }
  report() { # report <name> <ok 0|1>
    if [ "$2" = 1 ]; then echo "ok    $1"; else echo "FAIL  $1: exit $code, /usr/local/valar: $(ls -la /usr/local/valar /usr/local/valar/bin 2>&1 | tr '\n' ' ')"; echo "$out" | sed 's/^/      /'; fail=1; fi
  }

  clean
  out="$(sudo sh -c 'umask 077; exec env -i PATH="$1" VALAR_DOWNLOAD_URL="$2" VALAR_NO_SETUP=1 sh "$3"' sh "$PATH" "$STUB" "$FIX/install.sh" 2>&1 </dev/null)"
  code=$?
  ok=0; machine_ok && ok=1
  report "machine layout under umask 077: both folders 0755, every account runs valar" "$ok"

  clean
  sudo cp "$FIX/install.sh" /usr/local/bin/valar # an earlier root install's own file
  machine_install
  ok=0; machine_ok && ok=1
  report "an earlier root install's /usr/local/bin/valar becomes the link" "$ok"

  clean
  sudo mkdir -m 0755 /usr/local/valar /usr/local/valar-victim && sudo chmod 0700 /usr/local/valar-victim
  sudo ln -s /usr/local/valar-victim /usr/local/valar/bin
  machine_install
  ok=0
  case "$out" in *"/usr/local/valar/bin is not a folder only root can change"*) ok=1 ;; esac
  case "$out" in *"Downloading valar"*) ok=0 ;; esac
  if [ "$code" = 0 ] || [ "$(owner_mode /usr/local/valar-victim)" != "0 700" ] || [ -n "$(sudo ls -A /usr/local/valar-victim)" ] \
     || [ -e /usr/local/bin/valar ]; then ok=0; fi
  report "bin a link to a root-only folder: refused before any download, that folder unchanged" "$ok"

  clean
  sudo mkdir -m 0755 /usr/local/valar && sudo chown "$(id -u)" /usr/local/valar
  machine_install
  ok=0
  case "$out" in *"/usr/local/valar is not a folder only root can change"*) ok=1 ;; esac
  if [ "$code" = 0 ] || [ -e /usr/local/valar/bin ] || [ -e /usr/local/bin/valar ]; then ok=0; fi
  report "/usr/local/valar another account's: refused, nothing written" "$ok"

  clean
  sudo chown "$(id -u)" /usr/local
  machine_install
  ok=0
  case "$out" in *"/usr/local is not owned by root, or another account can change it"*) ok=1 ;; esac
  case "$out" in *"Downloading valar"*) ok=0 ;; esac
  if [ "$code" = 0 ] || [ -e /usr/local/valar ] || [ -e /usr/local/bin/valar ]; then ok=0; fi
  sudo chown 0 /usr/local
  report "/usr/local the person's: refused before any download, nothing written" "$ok"

  clean
  p="$(mktemp -d)"
  machine_install VALAR_PREFIX="$p/bin"
  ok=0
  if [ "$code" = 0 ] && [ -x "$p/bin/valar" ] && [ ! -e /usr/local/bin/valar ] && [ ! -e /usr/local/valar ]; then ok=1; fi
  report "as root with VALAR_PREFIX: that folder, no link" "$ok"
  sudo rm -rf "$p"

  clean
  sudo mkdir -m 0755 /usr/local/valar /usr/local/valar/bin /usr/local/valar/bin/valar
  machine_install
  ok=0
  case "$out" in *"/usr/local/valar/bin/valar is a folder, not the valar binary"*) ok=1 ;; esac
  if [ "$code" = 0 ] || [ -n "$(sudo ls -A /usr/local/valar/bin/valar)" ] || [ -e /usr/local/bin/valar ]; then ok=0; fi
  report "a folder where the binary goes: refused, nothing written into it" "$ok"

  clean
  # Two installs at once, as an enrollment run beside a scheduled one: both end well, one binary
  # in place, no staging file left.
  ( machine_install; echo "$code" >"$FIX/first.code" ) &
  machine_install
  wait
  first="$(cat "$FIX/first.code")"; rm -f "$FIX/first.code"
  ok=0
  if [ "$first" = 0 ] && machine_ok && [ -z "$(ls -A /usr/local/valar/bin | grep -v '^valar$')" ]; then ok=1; fi
  report "two installs at once: both succeed, no staging file left" "$ok"

  # An ostree system links /usr/local to /var/usrlocal. Linux only: macOS keeps /usr read-only.
  if [ "$(uname -s)" = Linux ] && [ ! -e /var/usrlocal ]; then
    clean
    sudo mv /usr/local /var/usrlocal && sudo ln -s /var/usrlocal /usr/local
    machine_install
    ok=0; machine_ok && [ -d /var/usrlocal/valar/bin ] && ok=1
    sudo rm -rf /var/usrlocal/valar /var/usrlocal/bin/valar
    sudo rm /usr/local && sudo mv /var/usrlocal /usr/local
    report "/usr/local a link to a root-only /var/usrlocal: installs" "$ok"
  fi

  clean
  usrlocal_restore
fi

exit "$fail"
