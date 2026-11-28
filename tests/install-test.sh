#!/usr/bin/env bash
# Sandboxed tests for install.sh.
#
#   bash tests/install-test.sh
#
# No network and no writes outside a temp directory. Each case gets a private
# HOME, a private install root, a narrowed PATH (a symlink farm of the host
# tools the installer needs), and stubs for the package managers, curl and
# proot-distro. Writes aimed at /usr/local/bin are redirected into the case
# directory, so the host install path is never touched.
#
# Not covered: the non-root ~/.local/bin fallback. As root /usr/local/bin is
# always writable, so that branch needs the suite run as an unprivileged user.
set -uo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
INSTALLER="$REPO_ROOT/install.sh"
OC_AUTO="$REPO_ROOT/oc-auto"

[ -f "$INSTALLER" ] || { echo "missing $INSTALLER" >&2; exit 1; }
[ -f "$OC_AUTO" ]   || { echo "missing $OC_AUTO" >&2; exit 1; }

REAL_INSTALL=$(command -v install) || { echo "install(1) required" >&2; exit 1; }
REAL_LN=$(command -v ln)           || { echo "ln(1) required" >&2; exit 1; }
REAL_GREP=$(command -v grep)       || { echo "grep(1) required" >&2; exit 1; }
REAL_UNAME=$(command -v uname)     || { echo "uname(1) required" >&2; exit 1; }

TMPROOT=$(mktemp -d "${TMPDIR:-/tmp}/ocb-install-test.XXXXXX") || exit 1
trap 'rm -rf "$TMPROOT"' EXIT

PASS=0; FAIL=0
pass(){ PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail(){ FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '       %s\n' "$2"; }
ok(){ local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
is(){ local d=$1 got=$2 want=$3; if [ "$got" = "$want" ]; then pass "$d"; else fail "$d" "got '$got', want '$want'"; fi; }
has(){ local d=$1 pat=$2 file=$3; if grep -qF -- "$pat" "$file" 2>/dev/null; then pass "$d"; else fail "$d" "missing: $pat"; fi; }
lacks(){ local d=$1 pat=$2 file=$3; if grep -qF -- "$pat" "$file" 2>/dev/null; then fail "$d" "unexpected: $pat"; else pass "$d"; fi; }
title(){ printf '\n\033[1m%s\033[0m\n' "$1"; }

# --- sandbox plumbing -------------------------------------------------------

# Narrow PATH for the installer: only the host tools it actually calls.
SYSBIN="$TMPROOT/sysbin"
mkdir -p "$SYSBIN"
for c in bash sed grep uname id mktemp cp chmod mkdir dirname cat head rm; do
  p=$(command -v "$c" 2>/dev/null) && ln -s "$p" "$SYSBIN/$c"
done

# Write a stub, expanding @PLACEHOLDER@ tokens to real paths.
mkstub(){
  local n=$1
  cat > "$STUB/$n"
  sed -i "s|@SB@|$SB|g; s|@NAME@|$n|g; s|@REAL_INSTALL@|$REAL_INSTALL|g; \
s|@REAL_LN@|$REAL_LN|g; s|@REAL_GREP@|$REAL_GREP|g; \
s|@REAL_UNAME@|$REAL_UNAME|g; s|@REPO_OC_AUTO@|$OC_AUTO|g" "$STUB/$n"
  chmod +x "$STUB/$n"
}

new_case(){
  CASE="$TMPROOT/$1"
  mkdir -p "$CASE/bin" "$CASE/home" "$CASE/tmp" "$CASE/root"
  STUB="$CASE/bin"
  SB="$CASE"

  # install(1): redirect the install prefix into the sandbox.
  mkstub install <<'EOS'
#!/bin/bash
args=("$@"); last=$(( ${#args[@]} - 1 ))
if [[ ${args[$last]} == /usr/local/bin/* ]]; then
  args[$last]="@SB@/root${args[$last]}"
  mkdir -p "$(dirname "${args[$last]}")"
fi
exec "@REAL_INSTALL@" "${args[@]}"
EOS

  # ln(1): rewrite only when the destination is the install prefix, so the
  # Termux rootfs symlink keeps its literal /usr/local/bin/oc-auto target.
  mkstub ln <<'EOS'
#!/bin/bash
args=("$@"); last=$(( ${#args[@]} - 1 ))
if [[ ${args[$last]} == /usr/local/bin/* ]]; then
  for i in "${!args[@]}"; do
    [[ ${args[$i]} == /usr/local/bin/* ]] && args[$i]="@SB@/root${args[$i]}"
  done
  mkdir -p "$(dirname "${args[$last]}")"
fi
exec "@REAL_LN@" "${args[@]}"
EOS

  mkstub sudo <<'EOS'
#!/bin/bash
exec "$@"
EOS
}

mkpkg(){ mkstub "$1" <<'EOS'
#!/bin/bash
printf '@NAME@ %s\n' "$*" >> "@SB@/pkg.log"
exit 0
EOS
}

mkcurl(){ mkstub curl <<'EOS'
#!/bin/bash
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
printf 'curl %s\n' "$url" >> "@SB@/curl.log"
[ -n "${CURL_FAIL:-}" ] && exit 22
[ -n "$out" ] || exit 0
case "$url" in
  */oc-auto)
    cp "@REPO_OC_AUTO@" "$out"
    [ -n "${CURL_VERSION:-}" ] && sed -i "s|^VERSION=.*|VERSION=\"${CURL_VERSION}\"|" "$out"
    ;;
  *) : > "$out" ;;
esac
exit 0
EOS
}

mkproot(){ mkstub proot-distro <<'EOS'
#!/bin/bash
printf 'proot-distro %s\n' "$*" >> "@SB@/proot.log"
[ "${1:-}" = login ] && [ -n "${PROOT_LOGIN_FAIL:-}" ] && exit 1
exit 0
EOS
}

mkuname_darwin(){ mkstub uname <<'EOS'
#!/bin/bash
[ "${1:-}" = -s ] && { echo Darwin; exit 0; }
exec "@REAL_UNAME@" "$@"
EOS
}

mkgrep_wsl(){ mkstub grep <<'EOS'
#!/bin/bash
case "$*" in *"/proc/version"*) exit 0 ;; esac
exec "@REAL_GREP@" "$@"
EOS
}

run(){ # <case dir> [ENV=VAL ...]
  local dir=$1; shift
  env -i PATH="$dir/bin:$SYSBIN" HOME="$dir/home" TMPDIR="$dir/tmp" "$@" \
    bash "$INSTALLER" >"$dir/out" 2>"$dir/err"
}

run_piped(){ # <case dir> [ENV=VAL ...]  — no BASH_SOURCE, like curl | bash
  local dir=$1; shift
  env -i PATH="$dir/bin:$SYSBIN" HOME="$dir/home" TMPDIR="$dir/tmp" "$@" \
    bash -s <"$INSTALLER" >"$dir/out" 2>"$dir/err"
}

# --- cases ------------------------------------------------------------------

title "1. Release consistency (installer pin vs engine)"
EXPECTED=$(sed -n 's/^EXPECTED_VERSION="\([^"]*\)".*/\1/p' "$INSTALLER" | head -1)
ACTUAL=$(sed -n 's/^VERSION="\([^"]*\)".*/\1/p' "$OC_AUTO" | head -1)
is "EXPECTED_VERSION matches oc-auto VERSION" "$ACTUAL" "$EXPECTED"
RAW_BRANCH=$(sed -n 's|^REPO_RAW=".*/\(v[0-9][0-9.]*\)"$|\1|p' "$INSTALLER" | head -1)
is "REPO_RAW points at the release branch" "$RAW_BRANCH" "v${EXPECTED%.*}"

title "2. Native root install"
new_case native-root
rc=0; run "$CASE" || rc=$?
is "exit code" "$rc" 0
has "host detected" "Host detected: Linux" "$CASE/out"
has "install target" "Install target: /usr/local/bin" "$CASE/out"
ok "engine installed" test -x "$CASE/root/usr/local/bin/oc-auto"
ok "engine bytes match repo" cmp -s "$OC_AUTO" "$CASE/root/usr/local/bin/oc-auto"
ok "ocb is a symlink" test -L "$CASE/root/usr/local/bin/ocb"
ok "ocb resolves" test -x "$CASE/root/usr/local/bin/ocb"
has "completion message" "✅ done" "$CASE/out"
has "PATH hint" "Add /usr/local/bin to PATH" "$CASE/out"

title "3. Version mismatch aborts before install"
new_case mismatch
mkdir -p "$CASE/kit"
cp "$INSTALLER" "$CASE/kit/install.sh"
printf 'VERSION="9.9.9"\n' > "$CASE/kit/oc-auto"
rc=0
env -i PATH="$CASE/bin:$SYSBIN" HOME="$CASE/home" TMPDIR="$CASE/tmp" \
  bash "$CASE/kit/install.sh" >"$CASE/out" 2>"$CASE/err" || rc=$?
is "exit code" "$rc" 1
has "names fetched and expected versions" "v9.9.9, expected v$EXPECTED" "$CASE/err"
has "explains the fix" "fix REPO_RAW and EXPECTED_VERSION together" "$CASE/err"
ok "nothing installed" test ! -e "$CASE/root/usr/local/bin/oc-auto"
ok "staged engine cleaned up" test -z "$(ls -A "$CASE/tmp" 2>/dev/null)"

title "4. Unreadable VERSION is reported, not installed"
new_case unknown-version
mkdir -p "$CASE/kit"
cp "$INSTALLER" "$CASE/kit/install.sh"
printf '#!/bin/sh\ntrue\n' > "$CASE/kit/oc-auto"
rc=0
env -i PATH="$CASE/bin:$SYSBIN" HOME="$CASE/home" TMPDIR="$CASE/tmp" \
  bash "$CASE/kit/install.sh" >"$CASE/out" 2>"$CASE/err" || rc=$?
is "exit code" "$rc" 1
has "reports unknown version" "vunknown, expected v$EXPECTED" "$CASE/err"
ok "nothing installed" test ! -e "$CASE/root/usr/local/bin/oc-auto"

title "5. Piped install fetches the engine with curl"
new_case piped
mkcurl
rc=0; run_piped "$CASE" || rc=$?
is "exit code" "$rc" 0
has "fetched oc-auto" "curl " "$CASE/curl.log"
ok "engine installed" test -x "$CASE/root/usr/local/bin/oc-auto"
ok "engine bytes match repo" cmp -s "$OC_AUTO" "$CASE/root/usr/local/bin/oc-auto"

title "6. Failed download aborts the piped install"
new_case piped-fail
mkcurl
rc=0; run_piped "$CASE" CURL_FAIL=1 || rc=$?
is "exit code" "$rc" 22
ok "nothing installed" test ! -e "$CASE/root/usr/local/bin/oc-auto"

title "7. Unknown package manager still installs"
new_case no-pkg
rc=0; run "$CASE" || rc=$?
is "exit code" "$rc" 0
has "warns" "No known package manager" "$CASE/err"
ok "engine installed" test -x "$CASE/root/usr/local/bin/oc-auto"

title "8. apt-get is preferred over dnf"
new_case apt-preferred
mkpkg apt-get; mkpkg dnf
rc=0; run "$CASE" || rc=$?
is "exit code" "$rc" 0
has "apt-get used" "apt-get " "$CASE/pkg.log"
lacks "dnf not used" "dnf " "$CASE/pkg.log"

title "9. dnf fallback"
new_case dnf-fallback
mkpkg dnf
rc=0; run "$CASE" || rc=$?
is "exit code" "$rc" 0
has "dnf used" "dnf " "$CASE/pkg.log"

title "10. pacman fallback"
new_case pacman-fallback
mkpkg pacman
rc=0; run "$CASE" || rc=$?
is "exit code" "$rc" 0
has "pacman used" "pacman " "$CASE/pkg.log"

title "11. macOS host uses brew"
new_case macos
mkuname_darwin; mkpkg brew
rc=0; run "$CASE" || rc=$?
is "exit code" "$rc" 0
has "host detected" "Host detected: macOS" "$CASE/out"
has "brew used" "brew " "$CASE/pkg.log"
ok "engine installed" test -x "$CASE/root/usr/local/bin/oc-auto"

title "12. WSL host is reported as WSL"
new_case wsl
mkgrep_wsl; mkpkg apt-get
rc=0; run "$CASE" || rc=$?
is "exit code" "$rc" 0
has "host detected" "Host detected: WSL" "$CASE/out"

title "13. Termux: fresh Ubuntu container"
new_case termux-fresh
PREFIX_DIR="$CASE/data/data/com.termux/files/usr"
mkdir -p "$PREFIX_DIR/bin" "$PREFIX_DIR/tmp"
mkpkg pkg; mkproot
rc=0; run "$CASE" PREFIX="$PREFIX_DIR" || rc=$?
is "exit code" "$rc" 0
has "host detected" "Host detected: Termux (Android)" "$CASE/out"
has "container installed" "proot-distro install ubuntu" "$CASE/proot.log"
ROOTFS="$PREFIX_DIR/var/lib/proot-distro/containers/ubuntu/rootfs"
ok "engine in rootfs" test -x "$ROOTFS/usr/local/bin/oc-auto"
ok "rootfs engine matches repo" cmp -s "$OC_AUTO" "$ROOTFS/usr/local/bin/oc-auto"
ok "rootfs ocb symlink" test -L "$ROOTFS/usr/local/bin/ocb"
ok "launcher installed" test -x "$PREFIX_DIR/bin/ocb"
has "launcher delegates to proot" "proot-distro login ubuntu --shared-tmp" "$PREFIX_DIR/bin/ocb"
has "completion message" "✅ done" "$CASE/out"
ok "staged engine removed" test ! -e "$PREFIX_DIR/tmp/oc-auto.install"

title "14. Termux: existing Ubuntu container is reused"
new_case termux-existing
PREFIX_DIR="$CASE/data/data/com.termux/files/usr"
mkdir -p "$PREFIX_DIR/bin" "$PREFIX_DIR/tmp"
mkdir -p "$PREFIX_DIR/var/lib/proot-distro/containers/ubuntu/rootfs"
mkpkg pkg; mkproot
rc=0; run "$CASE" PREFIX="$PREFIX_DIR" || rc=$?
is "exit code" "$rc" 0
has "container reused" "Ubuntu container: already installed" "$CASE/out"
lacks "no reinstall" "install ubuntu" "$CASE/proot.log"
ok "launcher installed" test -x "$PREFIX_DIR/bin/ocb"

title "15. Termux: piped install with a stale engine aborts"
new_case termux-stale
PREFIX_DIR="$CASE/data/data/com.termux/files/usr"
mkdir -p "$PREFIX_DIR/bin" "$PREFIX_DIR/tmp"
mkpkg pkg; mkproot; mkcurl
rc=0; run_piped "$CASE" PREFIX="$PREFIX_DIR" CURL_VERSION=9.9.9 || rc=$?
is "exit code" "$rc" 1
has "names fetched version" "v9.9.9, expected v$EXPECTED" "$CASE/err"
ok "no launcher written" test ! -e "$PREFIX_DIR/bin/ocb"
ok "staged engine removed" test ! -e "$PREFIX_DIR/tmp/oc-auto.install"

title "16. Termux: busy container skips the dependency check"
new_case termux-busy
PREFIX_DIR="$CASE/data/data/com.termux/files/usr"
mkdir -p "$PREFIX_DIR/bin" "$PREFIX_DIR/tmp"
mkpkg pkg; mkproot
rc=0; run "$CASE" PREFIX="$PREFIX_DIR" PROOT_LOGIN_FAIL=1 || rc=$?
is "exit code" "$rc" 0
has "container-in-use notice" "Ubuntu container is in use" "$CASE/out"
ok "launcher still installed" test -x "$PREFIX_DIR/bin/ocb"

# --- summary ----------------------------------------------------------------

printf '\n%s\n' "----------------------------------------"
printf 'checks: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
