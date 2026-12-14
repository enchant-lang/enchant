#!/bin/sh
# Install the latest Enchant native CLI (`ec`), standard libraries, and manual page.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh -s -- --prefix "$HOME/.local"
#
# Environment variables:
#   ENCHANT_VERSION          Release tag to install (default: latest release)
#   ENCHANT_CHANNEL          "stable" (default) or "nightly" (rolling main build)
#   ENCHANT_PREFIX           Self-contained prefix (<DIR>/bin and <DIR>/share)
#   ENCHANT_INSTALL_DIR      Binary directory override (default: $XDG_BIN_HOME or ~/.local/bin)
#   XDG_BIN_HOME             Default bin directory when ENCHANT_INSTALL_DIR is unset
#   XDG_DATA_HOME            Default share directory (default: ~/.local/share)
#   ENCHANT_REPO             GitHub owner/repo (default: enchant-lang/enchant)
#   ENCHANT_RELEASE_BASE_URL Override release download base URL (for mirrors/tests)
#   ENCHANT_API_BASE_URL     Override GitHub API base URL (for mirrors/tests)

set -eu

REPO="${ENCHANT_REPO:-enchant-lang/enchant}"
VERSION="${ENCHANT_VERSION:-}"
CHANNEL="${ENCHANT_CHANNEL:-stable}"
CHANNEL_EXPLICIT=0
if [ -n "${ENCHANT_CHANNEL:-}" ]; then
  CHANNEL_EXPLICIT=1
fi
PREFIX="${ENCHANT_PREFIX:-}"
DIR=""
NO_MAN=0

usage() {
  cat <<'EOF'
Install Enchant (`ec`) from GitHub Releases.

USAGE:
  install.sh [OPTIONS]

OPTIONS:
  --version <TAG>       Install a specific release tag (e.g. v2026.14 or latest)
  --channel <CHANNEL>   Release channel: stable (default) or nightly
  --prefix <DIR>        Install into <DIR>/bin and <DIR>/share
  --dir <DIR>           Install binary into <DIR> (sibling share if ending in /bin)
  --repo <OWNER/REPO>   GitHub repository (default: enchant-lang/enchant)
  --no-man              Skip installing the ec(1) manual page
  -h, --help            Show this help message

EXAMPLES:
  curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh
  curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh -s -- --channel nightly
  curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh -s -- --prefix /usr/local
EOF
}

say() {
  printf '%s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || die "--version requires a release tag"
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#--version=}"
      shift
      ;;
    --channel)
      [ "$#" -ge 2 ] || die "--channel requires stable or nightly"
      CHANNEL="$2"
      CHANNEL_EXPLICIT=1
      shift 2
      ;;
    --channel=*)
      CHANNEL="${1#--channel=}"
      CHANNEL_EXPLICIT=1
      shift
      ;;
    --prefix)
      [ "$#" -ge 2 ] || die "--prefix requires a directory path"
      PREFIX="$2"
      shift 2
      ;;
    --prefix=*)
      PREFIX="${1#--prefix=}"
      shift
      ;;
    --dir)
      [ "$#" -ge 2 ] || die "--dir requires a directory path"
      DIR="$2"
      shift 2
      ;;
    --dir=*)
      DIR="${1#--dir=}"
      shift
      ;;
    --repo)
      [ "$#" -ge 2 ] || die "--repo requires OWNER/REPO"
      REPO="$2"
      shift 2
      ;;
    --repo=*)
      REPO="${1#--repo=}"
      shift
      ;;
    --no-man)
      NO_MAN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

case "$REPO" in
  */*) ;;
  *) die "invalid repository '$REPO' (expected OWNER/REPO)" ;;
esac

case "$CHANNEL" in
  stable|nightly) ;;
  *) die "invalid channel '$CHANNEL' (expected stable or nightly)" ;;
esac

RELEASE_BASE="${ENCHANT_RELEASE_BASE_URL:-https://github.com/$REPO}"
API_BASE="${ENCHANT_API_BASE_URL:-https://api.github.com/repos/$REPO}"
RELEASE_BASE="${RELEASE_BASE%/}"
API_BASE="${API_BASE%/}"

detect_os() {
  raw_os="$(uname -s 2>/dev/null || echo unknown)"
  case "$raw_os" in
    Linux) printf 'linux' ;;
    Darwin) printf 'darwin' ;;
    *)
      die "unsupported operating system '$raw_os'. Build from source with Cargo or Nix: https://github.com/$REPO"
      ;;
  esac
}

detect_arch() {
  raw_arch="$(uname -m 2>/dev/null || echo unknown)"
  case "$raw_arch" in
    x86_64|amd64) printf 'x86_64' ;;
    aarch64|arm64) printf 'aarch64' ;;
    *)
      die "unsupported CPU architecture '$raw_arch'. Build from source with Cargo or Nix: https://github.com/$REPO"
      ;;
  esac
}

have_curl=0
have_wget=0
if command -v curl >/dev/null 2>&1; then
  have_curl=1
elif command -v wget >/dev/null 2>&1; then
  have_wget=1
else
  die "either curl or wget is required to download Enchant"
fi

need_cmd tar
need_cmd uname
need_cmd mktemp

download_file() {
  url="$1"
  dest="$2"
  if [ "$have_curl" -eq 1 ]; then
    curl -fsSL --retry 2 --connect-timeout 15 -A "enchant-installer" -o "$dest" "$url"
  else
    wget -q -T 15 -U "enchant-installer" -O "$dest" "$url"
  fi
}

fetch_api_json() {
  url="$1"
  token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  if [ "$have_curl" -eq 1 ]; then
    if [ -n "$token" ]; then
      curl -fsSL --connect-timeout 15 \
        -H "Accept: application/vnd.github+json" \
        -H "Authorization: Bearer $token" \
        -A "enchant-installer" "$url"
    else
      curl -fsSL --connect-timeout 15 \
        -H "Accept: application/vnd.github+json" \
        -A "enchant-installer" "$url"
    fi
  else
    if [ -n "$token" ]; then
      wget -q -T 15 -U "enchant-installer" \
        --header="Accept: application/vnd.github+json" \
        --header="Authorization: Bearer $token" \
        -O - "$url"
    else
      wget -q -T 15 -U "enchant-installer" \
        --header="Accept: application/vnd.github+json" \
        -O - "$url"
    fi
  fi
}

resolve_latest_tag() {
  # Prefer following the /releases/latest redirect (avoids unauthenticated GitHub API rate limits).
  effective=""
  if [ "$have_curl" -eq 1 ]; then
    effective="$(curl -fsSL -o /dev/null -w '%{url_effective}' --connect-timeout 15 -A "enchant-installer" "$RELEASE_BASE/releases/latest" 2>/dev/null || true)"
  fi
  case "$effective" in
    */releases/tag/*)
      tag="${effective##*/releases/tag/}"
      tag="${tag%%\?*}"
      tag="${tag%%#*}"
      if [ -n "$tag" ]; then
        printf '%s' "$tag"
        return 0
      fi
      ;;
  esac

  # Fallback: GitHub Releases API JSON.
  json="$(fetch_api_json "$API_BASE/releases/latest" 2>/dev/null || true)"
  if [ -n "$json" ]; then
    tag="$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
    if [ -n "$tag" ]; then
      printf '%s' "$tag"
      return 0
    fi
  fi
  return 1
}

validate_tag() {
  case "$1" in
    ''|*..*|*[!A-Za-z0-9._-]*)
      die "invalid release tag '$1'"
      ;;
  esac
}

sha256_file() {
  file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print tolower($NF)}'
  else
    die "required SHA-256 tool not found (install sha256sum, shasum, or openssl)"
  fi
}

lookup_checksum() {
  sums_file="$1"
  target="$2"
  awk -v target="$target" '
    NF >= 2 {
      name = $2
      sub(/^\*/, "", name)
      if (name == target) {
        print tolower($1)
        exit
      }
    }
  ' "$sums_file"
}

verify_checksum() {
  file="$1"
  sums_file="$2"
  name="$3"
  expected="$(lookup_checksum "$sums_file" "$name")"
  [ -n "$expected" ] || die "SHA256SUMS does not contain an entry for $name"
  case "$expected" in
    *[!0-9a-f]*) die "invalid SHA-256 digest in SHA256SUMS for $name" ;;
  esac
  [ "${#expected}" -eq 64 ] || die "invalid SHA-256 digest length in SHA256SUMS for $name"
  actual="$(sha256_file "$file")"
  if [ "$actual" != "$expected" ]; then
    die "SHA-256 mismatch for $name (expected $expected, got $actual)"
  fi
}

sibling_share() {
  case "$1" in
    */bin) printf '%s/share' "${1%/bin}" ;;
    */bin/) printf '%s/share' "${1%/bin/}" ;;
    *) printf '' ;;
  esac
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

resolve_destinations() {
  if [ -n "$PREFIX" ]; then
    BIN_DIR="$PREFIX/bin"
    SHARE_DIR="$PREFIX/share"
  elif [ -n "$DIR" ]; then
    BIN_DIR="$DIR"
    SHARE_DIR="$(sibling_share "$DIR")"
  else
    if [ -n "${ENCHANT_INSTALL_DIR:-}" ]; then
      BIN_DIR="$ENCHANT_INSTALL_DIR"
    elif [ -n "${XDG_BIN_HOME:-}" ]; then
      BIN_DIR="$XDG_BIN_HOME"
    elif [ -n "${HOME:-}" ]; then
      BIN_DIR="$HOME/.local/bin"
    else
      die "set HOME or pass --prefix or --dir"
    fi

    if [ -n "${XDG_DATA_HOME:-}" ]; then
      SHARE_DIR="$XDG_DATA_HOME"
    else
      sib="$(sibling_share "${ENCHANT_INSTALL_DIR:-}")"
      if [ -n "$sib" ]; then
        SHARE_DIR="$sib"
      elif [ -n "${HOME:-}" ]; then
        SHARE_DIR="$HOME/.local/share"
      else
        SHARE_DIR=""
      fi
    fi
  fi
}

in_path() {
  target_dir="$1"
  case ":${PATH:-}:" in
    *":$target_dir:"*) return 0 ;;
  esac
  return 1
}

OS="$(detect_os)"
ARCH="$(detect_arch)"
ARCHIVE="enchant-${OS}-${ARCH}.tar.gz"

if [ -n "$VERSION" ]; then
  TAG="$VERSION"
elif [ "$CHANNEL" = "nightly" ]; then
  TAG="latest"
else
  TAG="$(resolve_latest_tag || true)"
  [ -n "$TAG" ] || die "could not determine latest release for $REPO (pass --version TAG or check network connectivity)"
fi
validate_tag "$TAG"
if [ "$TAG" = "latest" ] && [ "$CHANNEL_EXPLICIT" -eq 0 ]; then
  CHANNEL="nightly"
fi

resolve_destinations

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/enchant-install.XXXXXX")"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

BASE_DL="$RELEASE_BASE/releases/download/$TAG"
SUMS_FILE="$TMP_DIR/SHA256SUMS"
ARCHIVE_FILE="$TMP_DIR/$ARCHIVE"
REV_FILE="$TMP_DIR/revision"

say "Downloading Enchant $TAG ($OS/$ARCH)..."

if ! download_file "$BASE_DL/SHA256SUMS" "$SUMS_FILE" 2>/dev/null; then
  die "release '$TAG' does not publish Enchant release checksums ($BASE_DL/SHA256SUMS). Try --channel nightly, specify --version, or install with Nix: nix profile install github:$REPO"
fi

if ! download_file "$BASE_DL/$ARCHIVE" "$ARCHIVE_FILE" 2>/dev/null; then
  die "no prebuilt archive '$ARCHIVE' found in release '$TAG' ($BASE_DL/$ARCHIVE). On unsupported or unprebuilt platforms, install with Nix (nix profile install github:$REPO) or build with Cargo."
fi

verify_checksum "$ARCHIVE_FILE" "$SUMS_FILE" "$ARCHIVE"
say "Verified SHA-256 checksum for $ARCHIVE"

REV=""
if download_file "$BASE_DL/revision" "$REV_FILE" 2>/dev/null; then
  if [ -n "$(lookup_checksum "$SUMS_FILE" "revision")" ]; then
    verify_checksum "$REV_FILE" "$SUMS_FILE" "revision"
  fi
  REV="$(tr -d ' \t\r\n' < "$REV_FILE")"
fi

# Validate archive entries before extraction (reject absolute paths and .. traversal).
LISTING="$TMP_DIR/tar.list"
tar -tzf "$ARCHIVE_FILE" > "$LISTING"
while IFS= read -r entry; do
  case "$entry" in
    /*|*/../*|*/..|../*|..)
      die "refusing unsafe path in archive: $entry"
      ;;
    enchant|enchant/*|./enchant|./enchant/*)
      ;;
    *)
      die "unexpected entry outside enchant/ in archive: $entry"
      ;;
  esac
done < "$LISTING"

EXTRACT_DIR="$TMP_DIR/extract"
mkdir -p "$EXTRACT_DIR"
tar -xzf "$ARCHIVE_FILE" -C "$EXTRACT_DIR"

PKG_ROOT="$EXTRACT_DIR/enchant"
if [ -x "$PKG_ROOT/bin/enchant-native" ]; then
  SRC_BIN="$PKG_ROOT/bin/enchant-native"
elif [ -x "$PKG_ROOT/bin/ec" ]; then
  SRC_BIN="$PKG_ROOT/bin/ec"
else
  die "archive is missing enchant/bin/enchant-native"
fi

# Smoke-test the downloaded binary before modifying any installed files.
INSTALLED_VER="$("$SRC_BIN" --version 2>&1)" || die "downloaded binary failed to execute (--version): $INSTALLED_VER"

# Atomically install executable and `ec` symlink.
mkdir -p "$BIN_DIR"
PID="$$"
TMP_BIN="$BIN_DIR/.enchant-native.ec-install.$PID.tmp"
cp "$SRC_BIN" "$TMP_BIN"
chmod 755 "$TMP_BIN"
mv -f "$TMP_BIN" "$BIN_DIR/enchant-native"

TMP_LINK="$BIN_DIR/.ec.ec-link.$PID.tmp"
rm -f "$TMP_LINK"
ln -s enchant-native "$TMP_LINK"
mv -f "$TMP_LINK" "$BIN_DIR/ec"

INSTALLED_SHARE=""
INSTALLED_MAN=""
NOW_UTC="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '')"

write_release_metadata() {
  dest="$1"
  dest_dir="$(dirname "$dest")"
  mkdir -p "$dest_dir"
  tmp_meta="$dest_dir/.release.json.ec-install.$PID.tmp"
  cat > "$tmp_meta" <<EOF
{
  "schema_version": 1,
  "repository": "$(json_escape "$REPO")",
  "tag": "$(json_escape "$TAG")",
  "rev": "$(json_escape "$REV")",
  "channel": "$(json_escape "$CHANNEL")",
  "version": "$(json_escape "$INSTALLED_VER")",
  "archive": "$(json_escape "$ARCHIVE")",
  "installed_at": "$(json_escape "$NOW_UTC")"
}
EOF
  mv -f "$tmp_meta" "$dest"
}

# Atomically install runtime libraries, manual page, and license.
if [ -n "$SHARE_DIR" ] && [ -d "$PKG_ROOT/share/enchant-native" ]; then
  mkdir -p "$SHARE_DIR"
  STAGE_SHARE="$SHARE_DIR/.enchant-native.ec-install.$PID.tmp"
  TARGET_SHARE="$SHARE_DIR/enchant-native"
  BACKUP_SHARE="$SHARE_DIR/.enchant-native.ec-old.$PID.tmp"
  rm -rf "$STAGE_SHARE" "$BACKUP_SHARE"
  cp -R "$PKG_ROOT/share/enchant-native" "$STAGE_SHARE"
  write_release_metadata "$STAGE_SHARE/.release.json"

  HAD_SHARE=0
  if [ -e "$TARGET_SHARE" ]; then
    HAD_SHARE=1
    mv "$TARGET_SHARE" "$BACKUP_SHARE"
  fi
  if ! mv "$STAGE_SHARE" "$TARGET_SHARE"; then
    if [ "$HAD_SHARE" -eq 1 ]; then
      mv "$BACKUP_SHARE" "$TARGET_SHARE" 2>/dev/null || true
    fi
    rm -rf "$STAGE_SHARE"
    die "failed to activate $TARGET_SHARE"
  fi
  if [ "$HAD_SHARE" -eq 1 ]; then
    rm -rf "$BACKUP_SHARE"
  fi
  INSTALLED_SHARE="$TARGET_SHARE"

  if [ "$NO_MAN" -eq 0 ] && [ -f "$PKG_ROOT/share/man/man1/ec.1" ]; then
    MAN_DIR="$SHARE_DIR/man/man1"
    mkdir -p "$MAN_DIR"
    TMP_MAN="$MAN_DIR/.ec.1.ec-install.$PID.tmp"
    cp "$PKG_ROOT/share/man/man1/ec.1" "$TMP_MAN"
    chmod 644 "$TMP_MAN"
    mv -f "$TMP_MAN" "$MAN_DIR/ec.1"
    INSTALLED_MAN="$MAN_DIR/ec.1"
  fi

  if [ -f "$PKG_ROOT/share/doc/enchant/LICENSE" ]; then
    DOC_DIR="$SHARE_DIR/doc/enchant"
    mkdir -p "$DOC_DIR"
    TMP_LIC="$DOC_DIR/.LICENSE.ec-install.$PID.tmp"
    cp "$PKG_ROOT/share/doc/enchant/LICENSE" "$TMP_LIC"
    chmod 644 "$TMP_LIC"
    mv -f "$TMP_LIC" "$DOC_DIR/LICENSE"
  fi
fi

# Best-effort user state receipt (also covers flat binary-only --dir installs).
STATE_ROOT="${XDG_STATE_HOME:-${HOME:+$HOME/.local/state}}"
if [ -n "$STATE_ROOT" ]; then
  write_release_metadata "$STATE_ROOT/enchant/install.json" 2>/dev/null || true
fi

say "Installed $INSTALLED_VER"
say "  binary: $BIN_DIR/ec"
if [ -n "$INSTALLED_SHARE" ]; then
  say "  share:  $INSTALLED_SHARE"
fi
if [ -n "$INSTALLED_MAN" ]; then
  say "  man:    $INSTALLED_MAN"
fi

if ! in_path "$BIN_DIR"; then
  say ""
  say "Note: $BIN_DIR is not on your PATH. Add it to your shell profile:"
  say "  export PATH=\"$BIN_DIR:\$PATH\""
fi
