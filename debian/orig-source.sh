#!/bin/bash
# Fetch the upstream binaries and desktop files, verify them against upstream's
# published sums, and assemble the orig tarball.
#
# THIS REPLACED uscan, which could not do the job, and the reasons are worth
# recording because the previous debian/watch looked like it worked:
#
#   * uscan's scrape of the releases page reported "no matching files for
#     version 0.46.1" for the main asset while that asset returned HTTP 200 to
#     curl - checked both ways. So the fetch failed for a reason that had
#     nothing to do with upstream.
#
#   * Both watch stanzas ended in "debian uupdate", so uscan ran uupdate, which
#     blocks on dch's "Press RETURN to continue". A fetch that waits for a
#     keystroke cannot run anywhere unattended. "--safe" suppresses the
#     download entirely rather than skipping uupdate.
#
#   * The desktop files were declared as component=desktop, and dpkg-source
#     unpacks a component tarball into a directory named for the component.
#     That would have put them in desktop/ while debian/rules looks for
#     share/, so the documented build had never been run.
#
# UPSTREAM'S SUM COVERS THE BINARY INSIDE THE ARCHIVE, not the archive itself,
# and having this backwards makes a good download look like tampering. The
# published file reads
#
#   9310e14d...  target/x86_64-unknown-linux-musl/release/zellij
#
# so each archive is unpacked to exactly that path and "sha256sum --check" runs
# against upstream's file as published, paths and all. Compare ruff and uv in
# this estate, where the published sum covers the tarball, and viu and jujutsu,
# where upstream publishes no sum and the recorded one is only what was
# observed on first fetch. THE DESKTOP FILES ARE THE EXCEPTION here: their
# .sha256sum names the tarball, so that one is checked in place.
#
# BOTH ARCHITECTURES GO IN ONE ORIG TARBALL, because debian/control says amd64
# and arm64 and a source package has to be able to build on either. The two
# archives each hold a single bare file called "zellij", so they would collide:
# they are staged as zellij-x86_64 and zellij-aarch64 and debian/rules picks by
# DEB_HOST_ARCH. Same arrangement as viu.
#
# NOTHING IS DOWNLOADED AT BUILD TIME. See debian/rules.
set -euo pipefail

version="${1:?usage: $0 <upstream-version>, e.g. 0.46.1}"
here="$(cd "$(dirname "$0")" && pwd)"
sums="$here/upstream/checksums"
base="https://github.com/zellij-org/zellij/releases/download/v${version}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cd "$work"
mkdir -p payload

for triple in x86_64-unknown-linux-musl aarch64-unknown-linux-musl; do
    echo "fetching zellij-${triple}.tar.gz and its .sha256sum" >&2
    curl -fsSL -o "zellij-${triple}.tar.gz" "${base}/zellij-${triple}.tar.gz"
    curl -fsSL -o "zellij-${triple}.sha256sum" "${base}/zellij-${triple}.sha256sum"
    # Unpacked to the path upstream's sums file names, so the check below is
    # run against that file exactly as published rather than a rewrite of it.
    mkdir -p "target/${triple}/release"
    tar xzf "zellij-${triple}.tar.gz" -C "target/${triple}/release"
    echo "verifying the ${triple} binary against upstream's published sum" >&2
    sha256sum --check --strict "zellij-${triple}.sha256sum"
    cp "target/${triple}/release/zellij" "payload/zellij-${triple%%-*}"
    chmod 0755 "payload/zellij-${triple%%-*}"
done

echo "fetching zellij-desktop-files.tar.gz and its .sha256sum" >&2
curl -fsSL -o zellij-desktop-files.tar.gz "${base}/zellij-desktop-files.tar.gz"
curl -fsSL -o zellij-desktop-files.sha256sum "${base}/zellij-desktop-files.sha256sum"
echo "verifying the desktop files against upstream's published sum" >&2
sha256sum --check --strict zellij-desktop-files.sha256sum
# This archive already holds share/ at its top level, which is where
# debian/rules looks for the desktop entry, the icons and the metainfo.
tar xzf zellij-desktop-files.tar.gz -C payload
test -d payload/share \
    || { echo "the desktop archive held no share/ at its top level" >&2; exit 1; }

# WHAT THE BUILD WILL CHECK. These are UPSTREAM'S OWN hash values - the checks
# above prove that - written under the names the orig tarball carries, because
# debian/rules can only check files that exist in the unpacked source.
#
# The desktop files are deliberately absent: dpkg-source unpacks share/ before
# the build runs, so there is no archive left to sum, exactly as with the orig
# tarball itself. The .dsc's own record of the orig tarball covers them.
( cd payload && sha256sum zellij-x86_64 zellij-aarch64 ) > "$sums"
cat "$sums" >&2

# --mtime="@0" so re-running this for the same version produces byte-identical
# output. Safe here, unlike in the jujutsu package, because everything out of
# this tarball reaches the package through "install" rather than "cp -a":
# install does not carry timestamps over, so nothing arrives dated 1970 for
# lintian to call an ancient file.
tar --sort=name --owner=root:0 --group=root:0 --mtime="@0" \
    -czf "$here/../../zellij_${version}.orig.tar.gz" \
    -C payload zellij-x86_64 zellij-aarch64 share
echo "wrote ../zellij_${version}.orig.tar.gz" >&2
