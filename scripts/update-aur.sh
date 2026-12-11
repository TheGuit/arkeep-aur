#!/usr/bin/env bash
# Renders each package of this repository for the latest stable Arkeep release
# and pushes it to the AUR when it differs from what the AUR holds.
#
# Runs as an unprivileged user on Arch Linux (makepkg refuses root), with
# base-devel, pacman-contrib, namcap, git, openssh and github-cli installed.
#
# Environment:
#   AUR_MAINTAINER  Maintainer line of the PKGBUILDs, "Name <e-mail>" (required)
#   AUR_GIT_NAME, AUR_GIT_EMAIL  Author of the AUR commits (required)
#   GH_TOKEN        Token for the GitHub API and attestation checks (required)
#   PACKAGES        Packages to publish (default: every package directory)
#   VERSION         Version to publish instead of the latest release
#   AUR_URL         Base URL of the AUR Git repositories
#                   (default: ssh://aur@aur.archlinux.org; a file:// URL tests)
#   DRY_RUN=1       Render, build and commit, but do not push
#   SKIP_BUILD=1    Do not build the packages before pushing
#   SUMMARY_FILE    File that receives a one-line Markdown summary
set -euo pipefail

: "${AUR_MAINTAINER:?}" "${AUR_GIT_NAME:?}" "${AUR_GIT_EMAIL:?}" "${GH_TOKEN:?}"
upstream='arkeep-io/arkeep'
aur_url="${AUR_URL:-ssh://aur@aur.archlinux.org}"
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

log() { printf '==> %s\n' "$*"; }
die() { printf '::error::%s\n' "$*" >&2; exit 1; }

version="${VERSION:-}"
if [[ -z "$version" ]]; then
  # releases/latest never returns a draft or a pre-release.
  tag="$(gh api "repos/${upstream}/releases/latest" --jq .tag_name)"
  version="${tag#v}"
fi
# pacman forbids '-' in pkgver: only plain stable versions are published.
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "refusing version '${version}'"
log "Arkeep ${version}"

if [[ -n "${PACKAGES:-}" ]]; then
  read -r -a packages <<<"$PACKAGES"
else
  packages=()
  for f in "$root"/*/PKGBUILD; do packages+=("$(basename "$(dirname "$f")")"); done
fi

# Checks every prebuilt archive against the release's checksums.txt and its
# GitHub build attestation, so that only what upstream's CI built is packaged.
verify_release_assets() {
  local dir="$1" sums="$work/checksums.txt" f sum asset n=0
  gh release download "v${version}" --repo "$upstream" --pattern checksums.txt \
    --output "$sums" --clobber
  for f in "$dir"/src/*.tar.gz; do
    [[ -e "$f" ]] || continue
    sum="$(sha256sum "$f" | cut -d' ' -f1)"
    asset="$(awk -v s="$sum" '$1 == s { print $2 }' "$sums")"
    [[ "$asset" == arkeep-agent_linux_*.tar.gz ]] \
      || die "$(basename "$f") is not an agent archive of checksums.txt of v${version}"
    gh attestation verify "$f" --repo "$upstream" >/dev/null \
      || die "$(basename "$f") has no valid attestation from ${upstream}"
    log "  ${asset}: checksum and attestation verified"
    n=$((n + 1))
  done
  (( n > 0 )) || die "no prebuilt archive was downloaded"
}

render() {
  local pkg="$1" dir="$2" rel="$3"
  rm -rf "$dir" && mkdir -p "$dir"
  cp -a "$root/$pkg/." "$dir/"
  sed -i "s|@AUR_MAINTAINER@|${AUR_MAINTAINER}|" "$dir/PKGBUILD"
  sed -i -e "s/^pkgver=.*/pkgver=${version}/" -e "s/^pkgrel=.*/pkgrel=${rel}/" "$dir/PKGBUILD"
  (cd "$dir" && SRCDEST="$dir/src" updpkgsums >/dev/null 2>&1) \
    || die "${pkg}: cannot download the sources of ${version}"
  if [[ "$pkg" == *-bin ]]; then verify_release_assets "$dir"; fi
  rm -rf "$dir/src"
  (cd "$dir" && makepkg --printsrcinfo >.SRCINFO)
}

# Files of the rendered package, PKGBUILD and .SRCINFO first.
package_files() {
  local f
  printf '%s\n' PKGBUILD .SRCINFO
  for f in "$1"/*; do [[ "$(basename "$f")" == PKGBUILD ]] || basename "$f"; done
}

same_files() {
  local f
  while read -r f; do cmp -s "$1/$f" "$2/$f" || return 1; done < <(package_files "$1")
}

changed=()
for pkg in "${packages[@]}"; do
  [[ -f "$root/$pkg/PKGBUILD" ]] || die "no package ${pkg} in this repository"
  log "${pkg}"
  aur="$work/aur-$pkg" build="$work/build-$pkg"
  git clone --quiet "${aur_url}/${pkg}.git" "$aur" 2>/dev/null \
    || die "${pkg}: cannot clone ${aur_url}/${pkg}.git"
  aur_ver='' aur_rel=0
  if [[ -f "$aur/.SRCINFO" ]]; then
    aur_ver="$(sed -n 's/^\tpkgver = //p' "$aur/.SRCINFO")"
    aur_rel="$(sed -n 's/^\tpkgrel = //p' "$aur/.SRCINFO")"
  fi
  log "  AUR has '${aur_ver:+${aur_ver}-${aur_rel}}'"

  # pkgrel is managed here, not in the repository: a new version starts at 1,
  # and a change of the packaging on the same version raises the AUR's by one.
  if [[ "$aur_ver" != "$version" ]]; then
    render "$pkg" "$build" 1
  else
    render "$pkg" "$build" "$aur_rel"
    if same_files "$build" "$aur"; then log "  up to date"; continue; fi
    render "$pkg" "$build" "$((aur_rel + 1))"
  fi
  mapfile -t files < <(package_files "$build")

  if [[ "${SKIP_BUILD:-}" != 1 ]]; then
    log "  building"
    (cd "$build" && makepkg --force --cleanbuild --noconfirm >"$work/$pkg.log" 2>&1) \
      || { tail -n 40 "$work/$pkg.log"; die "${pkg}: build failed"; }
    namcap "$build/PKGBUILD" "$build"/*.pkg.tar.zst || true
  fi

  for f in "${files[@]}"; do cp "$build/$f" "$aur/$f"; done
  rel="$(sed -n 's/^\tpkgrel = //p' "$aur/.SRCINFO")"
  if [[ "$aur_ver" == "$version" ]]; then msg="Packaging update: ${version}-${rel}"
  elif [[ -z "$aur_ver" ]]; then msg="Initial release: ${version}-${rel}"
  else msg="Update to ${version}-${rel}"; fi
  git -C "$aur" add -- "${files[@]}"
  git -C "$aur" -c user.name="$AUR_GIT_NAME" -c user.email="$AUR_GIT_EMAIL" \
    commit --quiet -m "$msg"
  log "  ${msg}"
  if [[ "${DRY_RUN:-}" == 1 ]]; then
    git -C "$aur" --no-pager show --stat HEAD
  else
    # The AUR only accepts the master branch.
    git -C "$aur" push --quiet origin HEAD:master
    log "  pushed"
  fi
  changed+=("$pkg")
done

log "changed: ${changed[*]:-none}"
if [[ -n "${SUMMARY_FILE:-}" ]]; then
  printf 'Arkeep %s: %s\n' "$version" "${changed[*]:-nothing to publish}" >>"$SUMMARY_FILE"
fi
