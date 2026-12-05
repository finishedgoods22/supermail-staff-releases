#!/bin/bash
# Installs Postal Staff for Linux on Arch Linux ARM (aarch64), from the staff releases repo, with the one line in
# docs/LINUX.md ("Install and updates"). That line carries Postal's update key and runs this file only once the
# signature on its last line checks (scripts/linux_release.py sign-script adds it when publishing).
# It reads the signed update feed, checks its signature with the key below (the one compiled into Postal), downloads
# the package the feed names, then hands both to one root step that copies them into a fresh folder only root can
# write, checks those copies again (signature, freshness, version, SHA-256, dependencies) and only then runs pacman.
# So nothing in your own folders can be swapped in while sudo waits for your password. After that the package's
# 15-minute timer keeps Postal up to date. scripts/linux_release.py publishes this file with the key filled in.
set -euo pipefail
FEED=https://raw.githubusercontent.com/finishedgoods22/supermail-staff-releases/main/linux/feed.txt
KEY_PEM='-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAKl+GnhmEPyx7J315s7gh363f3t56hD7oEOC/w7WZRH4=
-----END PUBLIC KEY-----'

# The checks, run first as you (for a quick, clear answer) and then as root on root's own copies (the ones that count).
CHECKS=$(cat <<'CHECKS'
PREFIX=https://github.com/finishedgoods22/supermail-staff-releases/releases/download/linux-v
die() { printf 'Postal was not installed: %s\n' "$*" >&2; exit 1; }

# check_feed DIR: DIR/feed.txt's signature (with DIR/key.pem) and every field; sets version, package, url, sum, size.
check_feed() {
  local dir=$1 expires
  # The last line is the signature of every byte above it.
  [[ $(tail -n 1 "$dir/feed.txt") == signature=* ]] || die "the update feed has no signature."
  head -n -1 "$dir/feed.txt" > "$dir/body"
  tail -n 1 "$dir/feed.txt" | sed 's/^signature=//' | base64 -d > "$dir/sig" 2>/dev/null || die "the update feed's signature is unreadable."
  openssl pkeyutl -verify -rawin -pubin -inkey "$dir/key.pem" -in "$dir/body" -sigfile "$dir/sig" >/dev/null 2>&1 \
    || die "the update feed's signature doesn't match Postal's key."
  field() { sed -n "s/^$1=//p" "$dir/body"; }
  version=$(field version) package=$(field package) url=$(field url) sum=$(field sha256) size=$(field size) expires=$(field expires)
  [[ $(field format) == postal-linux-feed-1 ]] || die "the update feed is a format this installer doesn't know."
  [[ $(field arch) == aarch64 ]] || die "the update feed is for another kind of machine."
  [[ $version =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || die "the update feed's version is unreadable."
  [[ $package == "postal-staff-$version-"*"-aarch64.pkg.tar.zst" && $package != */* ]] || die "the update feed names an unexpected file."
  [[ $url == "$PREFIX$version/$package" ]] || die "the update feed points somewhere unexpected."
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "the update feed's checksum is unreadable."
  [[ $size =~ ^[0-9]{1,10}$ ]] || die "the update feed's size is unreadable."
  [[ $expires =~ ^[0-9]{1,12}$ ]] || die "the update feed's dates are unreadable."
  (( expires >= $(date +%s) )) || die "the update feed is out of date (nobody has re-signed it for weeks), so it may be an old copy. Tell Luke or Mike."
}

# check_newer: never backwards. An old signed feed (a replayed copy) must not take Postal back a version; the same
# version is nothing to do. Going back on purpose is its own command: sudo postal-update rollback.
check_newer() {
  local installed order
  installed=$(pacman -Q postal-staff 2>/dev/null | awk '{print $2}' || true)
  installed=${installed%-*}
  [[ -n $installed ]] || return 0
  order=$(vercmp "$version" "$installed")
  if (( order == 0 )); then echo "Postal $installed is already installed and up to date."; exit 0; fi
  (( order > 0 )) || die "the update feed offers Postal $version, older than the $installed installed here. To go back a version on purpose: sudo postal-update rollback"
}

# check_package FILE: exactly the signed size and SHA-256.
check_package() {
  [[ $(stat -c %s "$1") == "$size" ]] || die "the download isn't the size the signed feed says."
  echo "$sum  $1" | sha256sum -c --quiet - >/dev/null 2>&1 || die "the download doesn't match the signed feed."
}
CHECKS
)

# As root, on root's copies: $1 is the folder you downloaded into, $2 the package's name.
ROOT_STEP=$(cat <<'ROOT'
set -euo pipefail
from=$1 claimed=$2
# postal-update's folder. (Only tests point it elsewhere; sudo clears the environment, so on a real run it's this one.)
state=${POSTAL_UPDATE_STATE:-/var/lib/postal-update}
cache=${POSTAL_UPDATE_CACHE:-/var/cache/postal-update}
stage=$(mktemp -d /var/tmp/postal-install.XXXXXXXX)   # root's own, mode 0700: nothing else can write in it
trap 'rm -rf -- "$stage"' EXIT
printf '%s\n' "$KEY_PEM" > "$stage/key.pem"
install -m 0644 "$from/feed.txt" "$stage/feed.txt"
check_feed "$stage"
[[ $package == "$claimed" ]] || die "the update feed changed while it was being installed."
check_newer
install -m 0644 "$from/$package" "$stage/$package"
check_package "$stage/$package"

# Every library Postal needs, at the version it was built against, before Postal itself: pacman would otherwise
# install or upgrade them alone from a possibly stale package list, a partial upgrade. So when any is missing or too
# old, the whole machine is brought up to date first (pacman -Syu, which lists what it will do and asks).
deps=$(bsdtar -xOf "$stage/$package" .PKGINFO | sed -n 's/^depend = //p')
[[ -n $deps ]] || die "the package names no dependencies."
missing=$(pacman -T $deps || true)
if [[ -n $missing ]]; then
  echo "Postal needs these system packages, newer or not yet installed: $(echo $missing)"
  echo "Bringing this machine's packages up to date first (pacman -Syu; it shows what it will change and asks)..."
  pacman -Syu --needed $(printf '%s\n' $missing | sed 's/[<>=].*//') || die "pacman didn't finish bringing the system up to date."
  missing=$(pacman -T $deps || true)
  [[ -z $missing ]] || die "these are still too old or missing after the upgrade: $(echo $missing)."
fi
# The updater's own lock (the same flock postal-update takes), so this install and the 15-minute update never run side by
# side and undo each other; then the installed version read once more, right before pacman.
install -d -m 0755 "$state"
exec 9>"$state/lock"
flock -w "${POSTAL_LOCK_WAIT:-300}" 9 || die "Postal's automatic update has been running for minutes; paste the line again shortly."
check_newer
pacman -U --noconfirm "$stage/$package" || die "pacman couldn't install it (its message is above)."
# Kept where postal-update keeps packages, so after the first update `sudo postal-update rollback` can come back to it.
install -d -m 0700 "$cache"
install -m 0644 "$stage/$package" "$cache/$package"
echo "Done. Open Postal from the app launcher, or run postal. It checks for updates every 15 minutes by itself."
ROOT
)

eval "$CHECKS"
[[ $(uname -m) == aarch64 ]] || die "this build is for 64-bit ARM (aarch64), and this machine is $(uname -m)."
command -v pacman >/dev/null || die "pacman isn't here; this installer is for Arch Linux ARM."
# Each tool and the Arch package it comes in.
for need in curl:curl openssl:openssl sha256sum:coreutils base64:coreutils stat:coreutils sudo:sudo bsdtar:libarchive \
            vercmp:pacman flock:util-linux; do
  command -v "${need%%:*}" >/dev/null || die "${need%%:*} is missing (it comes with Arch's ${need#*:} package: sudo pacman -S ${need#*:})."
done

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
printf '%s\n' "$KEY_PEM" > "$work/key.pem"
curl -fsSL --retry 3 --max-filesize 16384 -H 'Cache-Control: no-cache' -o "$work/feed.txt" "$FEED" || die "couldn't download the update feed."
check_feed "$work"
check_newer
echo "Downloading Postal $version..."
# Never more than the signed size: curl stops past it.
curl -fL --retry 3 --progress-bar --max-filesize "$size" -o "$work/$package" "$url" || die "couldn't download $package."
check_package "$work/$package"

echo "Installing Postal $version (sudo may ask for your password)..."
# KEY_PEM and the checks go to root inside the script text, never read back from your folders.
sudo bash -c "KEY_PEM='$KEY_PEM'"$'\n'"$CHECKS"$'\n'"$ROOT_STEP" postal-install "$work" "$package"
# signature=dwNxYx4y6QzelrLc2TKAoSiQucIb7pFGOL4gZIc55+wFYLB7R6wdYCCLLBlhchOHRM4B6h9zJDy+RTt1JGwBBg==
