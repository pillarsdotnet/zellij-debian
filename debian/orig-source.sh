#!/bin/bash
# Fetch everything the source build needs and write it as an orig tarball plus
# two components, so dpkg-buildpackage builds offline:
#
#   zellij_<v>.orig.tar.gz         upstream's source, at the pinned commit,
#                                  with upstream's own share/ tree laid over it
#   zellij_<v>.orig-vendor.tar.gz  every crate, from "cargo vendor --locked"
#
# THE DESKTOP FILES ARE STILL FETCHED AS AN UPSTREAM ASSET, not taken from the
# source tree, and that is deliberate: upstream publishes
# zellij-desktop-files.tar.gz with its own .sha256sum, so these are the one
# part of this package that still carries a sum upstream actually published.
# The archive holds share/ at its top level, which is exactly where
# debian/rules looks for the desktop entry, the icons and the metainfo, so it
# is laid over the cloned source and rules needs no change.
#
# BUILT FROM SOURCE, NOT REPACKAGED, and the reason is the scan rather than
# anything wrong with upstream's binary. A prebuilt Rust binary carries no
# record of what went into it: unlike Go, Rust embeds no module list, so
# `trivy rootfs` over upstream's binary reports "0 language-specific files"
# and the zero-findings rule passes without having read anything. Measured
# 2026-12-09 on the sibling viu package: a plain build scans as nothing, the
# same build through "cargo auditable" scans as "rustbinary" with its crate
# list. The gate is only worth running on a binary built with that data in it.
#
# THE SOURCE IS PINNED TO A COMMIT. Upstream does publish a sum, but of the
# BINARY INSIDE its release archive - the .sha256sum file names
# target/<triple>/release/zellij - so it says nothing about source, and there
# is no published sum for source. A commit id is upstream's own name for the
# tree, which the tag resolves to and which every clone verifies on arrival. A
# moved tag fails the check below instead of being packaged.
#
# THE TOOLCHAIN IS A PACKAGE, from Ubuntu's own Rust backport staging PPA - the
# one their rustc maintainer documentation names - which roles/sources
# references on the fleet as well. Every build requisite is then an apt package
# from a repository the estate already trusts, and that is the point: a
# toolchain curl'd from static.rust-lang.org and checked against a sum
# committed here was a second, private supply chain for the one component that
# compiles everything else. The archive alone cannot serve - it carries 1.97 at
# best in both series, while rumdl, ruff and uv declare rust-version 1.98,
# which cargo enforces. Which compiler is used is declared in exactly one
# place, debian/control's Build-Depends, and read from there below and by
# debian/rules.
#
# CRATES ARE VERIFIED BY CARGO, not by a sum recorded here: Cargo.lock carries
# a SHA-256 for every crate, "cargo vendor --locked" refuses to resolve
# anything the lock does not cover, and each vendored crate keeps its
# .cargo-checksum.json, which cargo re-checks on every build. The toolchain
# needs no sums here at all: apt verified the PPA's signature against a key
# fetched by fingerprint before it installed a byte.
#
# THE LOCK IS PATCHED BEFORE VENDORING, and that is not a detail: upstream
# locks a cookie with a published advisory, which debian/patches raises. The
# vendor component is therefore made from a patched copy while the orig
# tarball stays pristine; see the vendoring step below for why it has to be
# both at once.
set -euo pipefail

UPSTREAM_GIT=https://github.com/zellij-org/zellij.git

version="${1:?usage: $0 <upstream-version>}"
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../.."
work="$(mktemp -d)"
trap 'chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work"' EXIT

# The commit the release tag names, bumped with the version. Read from a file
# rather than hardcoded here so that following a new release touches the
# version, the changelog and this one line, and nothing else.
commit="$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' \
    "$here/upstream/source-commit" | tr -d '[:space:]')"
if ! printf '%s' "$commit" | grep -qE '^[0-9a-f]{40}$'; then
    echo "FATAL: debian/upstream/source-commit is not a full commit id." >&2
    exit 1
fi

# WHICH RUST, read from debian/control rather than written out here, so the
# compiler is declared in one place only: apt installs what Build-Depends
# names, this uses what apt installed, and debian/rules reads the same line the
# same way. Ubuntu's versioned rust packages install outside PATH, under
# /usr/lib/rust-<x.y>/bin, so the directory has to be named rather than found.
rustc_pkg="$(grep -oE '\brustc-1\.[0-9]+' "$here/control" | head -1 || true)"
if [ -z "$rustc_pkg" ]; then
    echo "FATAL: debian/control's Build-Depends names no rustc-<x.y>, so this" >&2
    echo "script cannot tell which compiler apt was asked for." >&2
    exit 1
fi
RUST_BIN="/usr/lib/rust-${rustc_pkg#rustc-}/bin"
if [ ! -x "$RUST_BIN/cargo" ]; then
    echo "FATAL: ${rustc_pkg} is not installed - no ${RUST_BIN}/cargo." >&2
    echo "Install this package's build dependencies first." >&2
    exit 1
fi
"$RUST_BIN/rustc" --version >&2

export SOURCE_DATE_EPOCH
SOURCE_DATE_EPOCH="$(dpkg-parsechangelog -l "$here/changelog" -STimestamp)"

# Reproducible archives, dated from debian/changelog rather than 1970.
# Not --mtime="@0": dpkg-deb clamps mtimes DOWN to SOURCE_DATE_EPOCH and will
# not raise one, so a 1970 tree ships files dated 1970.
pack() { # <directory under $work> <output>
    tar -C "$work" --sort=name --owner=0 --group=0 --numeric-owner \
        --mtime="@$SOURCE_DATE_EPOCH" -cf - "$1" | gzip -n > "$2"
    echo "wrote $(basename "$2")" >&2
}

echo "cloning zellij v${version} at ${commit}" >&2
# No --no-tags: with --branch naming an annotated tag, git then leaves
# refs/tags/<tag> pointing at a tag object it never fetched and warns "is not
# a commit!" on every later read of the repository. Harmless but alarming in a
# build log, and the shallow clone fetches only this tag's objects anyway.
git -c advice.detachedHead=false clone --quiet --depth 1 \
    --branch "v${version}" "$UPSTREAM_GIT" "$work/clone"
got="$(git -C "$work/clone" rev-parse HEAD)"
if [ "$got" != "$commit" ]; then
    echo "REFUSING: tag v${version} is not the commit this packaging pins." >&2
    echo "  pinned: $commit" >&2
    echo "  found:  $got" >&2
    echo "Upstream moved the tag, or the version is wrong. Read the" >&2
    echo "difference before raising debian/upstream/source-commit." >&2
    exit 1
fi
# A submodule would make the tree above incomplete without saying so, and the
# build would fail much later with a missing path. Refuse while it is cheap to
# understand.
if [ -e "$work/clone/.gitmodules" ]; then
    echo "REFUSING: upstream now uses submodules, which this script does" >&2
    echo "not fetch. The orig would be missing their contents." >&2
    exit 1
fi
test -f "$work/clone/Cargo.lock" || {
    echo "REFUSING: no Cargo.lock at ${commit}, so the crate set is not" >&2
    echo "pinned and --locked below could not hold anything to account." >&2
    exit 1
}
rm -rf "$work/clone/.git"
mv "$work/clone" "$work/zellij-${version}"

echo "fetching the desktop files and their published sum" >&2
# Verified against the sum upstream publishes beside the asset. That sum comes
# from the same place as the file it covers, so it catches a truncated or
# corrupted download rather than proving provenance - but it is upstream's own
# published sum, which is more than the source has, and it is the same check
# the repack made.
assets="https://github.com/zellij-org/zellij/releases/download/v${version}"
mkdir -p "$work/desktop"
for f in zellij-desktop-files.tar.gz zellij-desktop-files.sha256sum; do
    curl -fsSL -o "$work/desktop/$f" "${assets}/${f}"
done
( cd "$work/desktop" && sha256sum --check --strict zellij-desktop-files.sha256sum )
tar -xzf "$work/desktop/zellij-desktop-files.tar.gz" -C "$work/desktop"
test -d "$work/desktop/share" || {
    echo "REFUSING: the desktop archive held no share/ at its top level," >&2
    echo "which is where debian/rules looks for the desktop entry, the" >&2
    echo "icons and the metainfo." >&2
    exit 1
}
# Laid over the source tree rather than shipped as a component: dpkg-source
# unpacks a component into a directory named for the component, which would
# put these in desktop/ while debian/rules looks for share/. That mismatch
# was a real bug in this package's history and is recorded here so it is not
# reintroduced.
cp -a "$work/desktop/share" "$work/zellij-${version}/share"

echo "vendoring crates against the patched Cargo.lock" >&2
# A COPY IS PATCHED, AND THE TREE THAT BECOMES THE ORIG TARBALL IS NOT. The
# orig has to stay exactly as upstream published it so dpkg-source can apply
# debian/patches at build time and so the commit pinned above still describes
# it. The vendor component, though, has to match what the build will actually
# resolve - which is the patched lock - so it is made from a patched copy.
#
# Vendoring from the unpatched tree would ship the very crate the patch exists
# to replace, and the build would then fail on a checksum that no vendored
# crate satisfies: "--offline --locked" holds the lock and the vendor
# directory to each other, so they must be made from the same lock.
cp -a "$work/zellij-${version}" "$work/patched"
while read -r patch; do
    case "$patch" in ''|'#'*) continue ;; esac
    patch -d "$work/patched" -p1 --quiet < "$here/patches/$patch"
done < "$here/patches/series"
# --locked, so this cannot quietly resolve to a crate Cargo.lock does not
# name. CARGO_HOME inside $work keeps the registry cache out of $HOME.
( cd "$work/patched" \
  && CARGO_HOME="$work/cargohome" PATH="$RUST_BIN:$PATH" \
     cargo vendor --locked "$work/vendor" >/dev/null )
echo "vendored $(find "$work/vendor" -maxdepth 1 -mindepth 1 -type d | wc -l) crates" >&2

pack "zellij-${version}" "$out/zellij_${version}.orig.tar.gz"
pack vendor "$out/zellij_${version}.orig-vendor.tar.gz"
