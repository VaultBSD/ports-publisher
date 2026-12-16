#!/bin/sh
# Shared helpers for the VaultBSD poudriere build scripts (POSIX sh, FreeBSD).
#
# Required environment:
#   PORTS_DIR   checkout of VaultBSD/ports (the ports overlay + poudriere/ config)
# Optional environment:
#   POUDRIERE_DATA   poudriere data dir (default /usr/local/poudriere/data)

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
export ROOT

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "==> $*"; }

require_ports_dir() {
  [ -n "${PORTS_DIR:-}" ] || die "PORTS_DIR is not set"
  [ -f "$PORTS_DIR/poudriere/targets.conf" ] || die "$PORTS_DIR is not a VaultBSD ports checkout"
  PORTS_DIR=$(CDPATH='' cd -- "$PORTS_DIR" && pwd)
  export PORTS_DIR
}

POUDRIERE_DATA=${POUDRIERE_DATA:-/usr/local/poudriere/data}
export POUDRIERE_DATA

OVERLAY_NAME=vaultbsd_overlay

# list_targets -> one target name per line
list_targets() {
  awk '/^[[:space:]]*(#|$)/ { next } { print $1 }' "$PORTS_DIR/poudriere/targets.conf"
}

# target_field <target> <field-number 2..4>
target_field() {
  awk -v t="$1" -v n="$2" '/^[[:space:]]*(#|$)/ { next } $1 == t { print $n; found = 1 } END { exit !found }' \
    "$PORTS_DIR/poudriere/targets.conf" || die "unknown target '$1'"
}

target_jail()         { target_field "$1" 2; }
target_src_branch()   { target_field "$1" 3; }
target_ports_branch() { target_field "$1" 4; }

# Name of the poudriere base ports tree for a ports branch (2026Q4 -> base_2026Q4).
ports_tree_name() { echo "base_$(echo "$1" | tr '/-' '__')"; }

# Prebuilt-package branch used by poudriere for dependencies.
pkg_fetch_branch() {
  case "$1" in
    releng-*) echo quarterly ;;
    *)        echo latest ;;
  esac
}

# print_pkglist [target]: origins (with optional @flavor) for a target.
print_pkglist() {
  awk -v want="${1:-}" '
    /^[[:space:]]*(#|$)/ { next }
    {
      skip = 0
      if (NF >= 2 && $2 ~ /^!/) {
        n = split(substr($2, 2), ex, ",")
        for (i = 1; i <= n; i++) if (want != "" && ex[i] == want) skip = 1
      }
      if (!skip) print $1
    }
  ' "$PORTS_DIR/poudriere/pkglist"
}

validate_poudriere_conf() {
  if [ -f /usr/local/etc/poudriere.conf ]; then
    sh -e -c '. /usr/local/etc/poudriere.conf' || die "invalid /usr/local/etc/poudriere.conf"
  fi
  if [ -f /usr/local/etc/poudriere.d/poudriere.conf ]; then
    sh -e -c '. /usr/local/etc/poudriere.d/poudriere.conf' || die "invalid /usr/local/etc/poudriere.d/poudriere.conf"
  fi
}

sync_poudriere_config() {
  jail=${1:?Usage: sync_poudriere_config <jail>}
  install -d -m 0755 /usr/local/etc/poudriere.d /var/cache/distfiles /var/cache/ccache /usr/local/poudriere/data/cache/tmp
  if [ ! -f /var/cache/ccache/ccache.conf ]; then
    cat > /var/cache/ccache/ccache.conf <<'CC'
# 100G: the four target jails (15.1/15.2/stable-15/current-16) share this
# cache; 20G filled up and evicted objects between builds.
max_size = 100G
compression = true
sloppiness = time_macros
CC
  fi
  if [ -f "$PORTS_DIR/poudriere/poudriere.conf" ]; then
    install -m 0644 "$PORTS_DIR/poudriere/poudriere.conf" /usr/local/etc/poudriere.d/poudriere.conf
  fi
  if [ -f "$PORTS_DIR/poudriere/make.conf" ]; then
    install -m 0644 "$PORTS_DIR/poudriere/make.conf" "/usr/local/etc/poudriere.d/${jail}-make.conf"
  fi
  validate_poudriere_conf
}

resolve_base_ports_dir() {
  tree=${1:?Usage: resolve_base_ports_dir <tree>}
  base_dir=$(poudriere ports -l -q </dev/null 2>/dev/null | awk -v t="$tree" '$1 == t { print $NF; exit }' || true)
  [ -n "$base_dir" ] && [ -d "$base_dir" ] || die "base ports tree '$tree' directory not found"
  printf '%s\n' "$base_dir"
}

resolve_distfiles_cache() {
  cache_dir=$(sh -e -c '
    DISTFILES_CACHE=/usr/ports/distfiles
    [ -f /usr/local/etc/poudriere.conf ] && . /usr/local/etc/poudriere.conf
    [ -f /usr/local/etc/poudriere.d/poudriere.conf ] && . /usr/local/etc/poudriere.d/poudriere.conf
    printf "%s\n" "$DISTFILES_CACHE"
  ')
  printf '%s\n' "${cache_dir:-/usr/ports/distfiles}"
}

align_base_tree_to_pkg_repo() {
  jail=${1:?Usage: align_base_tree_to_pkg_repo <jail> <tree> <fetch_branch>}
  tree=${2:?}
  fetch_branch=${3:?}
  [ "${align_base_tree:-1}" = 1 ] || return 0
  base_ports_dir=$(resolve_base_ports_dir "$tree")
  if [ ! -d "$base_ports_dir/.git" ]; then
    log "WARNING: $base_ports_dir is not a git checkout; skipping pkg-repo alignment"
    return 0
  fi

  abi_major=$(poudriere jail -l -q </dev/null 2>/dev/null | awk -v j="$jail" '$1 == j { split($2, v, "."); print v[1]; exit }' || true)
  case "$abi_major" in
    ''|*[!0-9]*)
      log "WARNING: could not determine ABI major version for jail '$jail'; skipping pkg-repo alignment"
      return 0
      ;;
  esac

  distfiles_cache=$(resolve_distfiles_cache)
  mkdir -p "$distfiles_cache"
  cache="$distfiles_cache/.packagesite-FreeBSD-${abi_major}-amd64-${fetch_branch}.pkg"
  tmp="${cache}.tmp.$$"
  url="https://pkg.FreeBSD.org/FreeBSD:${abi_major}:amd64/${fetch_branch}/packagesite.pkg"

  rm -f -- "$tmp"
  curl_rc=0
  if [ -f "$cache" ]; then
    curl -fsSL -z "$cache" -o "$tmp" "$url" || curl_rc=$?
  else
    curl -fsSL -o "$tmp" "$url" || curl_rc=$?
  fi
  if [ "$curl_rc" -ne 0 ]; then
    rm -f -- "$tmp"
    log "WARNING: failed to fetch $url (rc=$curl_rc); continuing with current $tree checkout"
    return 0
  fi
  if [ -s "$tmp" ]; then
    chmod 0644 "$tmp"
    mv -f -- "$tmp" "$cache"
  else
    rm -f -- "$tmp"
  fi
  [ -s "$cache" ] || {
    log "WARNING: empty packagesite cache $cache; continuing with current $tree checkout"
    return 0
  }

  target_sha=$(tar -xOf "$cache" packagesite.yaml 2>/dev/null | awk '
    /"ports_top_checkout_unclean":"no"/ {
      ts = ""; sha = ""
      if (match($0, /"build_timestamp":"[^"]+"/)) {
        ts = substr($0, RSTART + 19, RLENGTH - 20)
      }
      if (match($0, /"ports_top_git_hash":"[^"]+"/)) {
        sha = substr($0, RSTART + 22, RLENGTH - 23)
      }
      if (ts != "" && sha != "" && ts > best_ts) {
        best_ts = ts
        best_sha = sha
      }
    }
    END { print best_sha }
  ' || true)

  if ! printf '%s\n' "$target_sha" | grep -Eq '^[0-9a-f]{40}$'; then
    log "WARNING: could not extract valid ports_top_git_hash from $cache (got '${target_sha}'); continuing with current $tree checkout"
    return 0
  fi

  current_sha=$(git -C "$base_ports_dir" rev-parse HEAD 2>/dev/null || true)
  if [ "$current_sha" = "$target_sha" ]; then
    log "base tree $tree already aligned to FreeBSD:${abi_major}:amd64/$fetch_branch ($target_sha)"
    return 0
  fi

  log "aligning base tree $tree ($current_sha -> $target_sha) to FreeBSD:${abi_major}:amd64/$fetch_branch"
  if ! git -C "$base_ports_dir" cat-file -e "${target_sha}^{commit}" 2>/dev/null; then
    if ! git -C "$base_ports_dir" fetch --depth=1 origin "$target_sha" </dev/null; then
      log "WARNING: failed to fetch $target_sha for $tree; continuing with $current_sha"
      return 0
    fi
  fi
  if ! git -C "$base_ports_dir" checkout -q -f -B "aligned-FreeBSD-${abi_major}-${fetch_branch}" "$target_sha" </dev/null; then
    log "WARNING: failed to checkout $target_sha in $base_ports_dir; continuing with $current_sha"
    return 0
  fi
}

find_release_asset_api_url() {
  # Given JSON from /repos/<owner>/<repo>/releases/tags/<tag> on stdin and $1=filename,
  # print the matching asset API URL (https://api.github.com/repos/.../releases/assets/<id>).
  target_name=${1:?}
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg n "$target_name" '.assets[]? | select(.name == $n) | .url // empty' | head -n 1
    return 0
  fi
  tr '{},' '\n' | awk -v want="$target_name" '
    /"url"[[:space:]]*:[[:space:]]*"https:\/\/api\.github\.com\/repos\/[^"]+\/releases\/assets\/[0-9]+"/ {
      u = $0
      sub(/^.*"url"[[:space:]]*:[[:space:]]*"/, "", u)
      sub(/".*$/, "", u)
      cur_url = u
    }
    /"name"[[:space:]]*:[[:space:]]*"/ {
      n = $0
      sub(/^.*"name"[[:space:]]*:[[:space:]]*"/, "", n)
      sub(/".*$/, "", n)
      if (n == want && cur_url != "") {
        print cur_url
        exit
      }
    }
  '
}

prefetch_vaultbsd_distfiles_for_port() {
  item=${1:?}
  base_ports_dir=${2:?}
  distfiles_cache=${3:?}
  allow_unverified=${4:-0}
  [ -n "${PORTS_REPO_TOKEN:-}" ] || return 0

  case "$item" in
    *@*) origin=${item%%@*}; flavor=${item#*@} ;;
    *)   origin=$item; flavor= ;;
  esac
  portdir="$PORTS_DIR/$origin"
  vars=$(make -C "$portdir" PORTSDIR="$base_ports_dir" ${flavor:+FLAVOR="$flavor"} \
    -V USE_GITHUB -V GH_ACCOUNT -V GH_PROJECT -V GH_TAGNAME -V MASTER_SITES -V DISTFILES -V DIST_SUBDIR -V DISTINFO_FILE)
  {
    IFS= read -r use_gh
    IFS= read -r gh_account
    IFS= read -r gh_project
    IFS= read -r gh_tagname
    IFS= read -r master_sites
    IFS= read -r distfiles
    IFS= read -r dist_subdir
    IFS= read -r distinfo_file
  } <<EOF
$vars
EOF
  case "$distinfo_file" in
    /*) ;;
    *)  distinfo_file="$portdir/$distinfo_file" ;;
  esac

  for df_spec in $distfiles; do
    case "$df_spec" in
      *:*) df=${df_spec%%:*}; df_group=${df_spec#*:} ;;
      *)   df=$df_spec; df_group= ;;
    esac

    source_kind=""
    rel_repo=""
    rel_tag=""

    if [ "$use_gh" = yes ] && [ "$gh_account" = VaultBSD ] && [ -n "$gh_project" ] && [ -n "$gh_tagname" ]; then
      case "$df" in
        "VaultBSD-${gh_project}-"*_GH0.tar.gz)
          source_kind="gh_archive"
          ;;
      esac
    fi

    if [ -z "$source_kind" ]; then
      for ms in $master_sites; do
        case "$ms" in
          *:*) ms_url=${ms%:*}; ms_group=${ms##*:} ;;
          *)   ms_url=$ms; ms_group= ;;
        esac
        if [ -n "$df_group" ] && [ "$ms_group" != "$df_group" ]; then
          continue
        fi
        case "$ms_url" in
          https://github.com/VaultBSD/*/releases/download/*)
            rest=${ms_url#https://github.com/VaultBSD/}
            rel_repo=${rest%%/releases/download/*}
            rel_tag=${rest#*/releases/download/}
            rel_tag=${rel_tag%/}
            if [ -n "$rel_repo" ] && [ -n "$rel_tag" ]; then
              source_kind="gh_release"
              break
            fi
            ;;
        esac
      done
    fi

    [ -n "$source_kind" ] || continue

    rel=${dist_subdir:+$dist_subdir/}$df
    dest="$distfiles_cache/$rel"
    expected_sha=""
    if [ -f "$distinfo_file" ]; then
      expected_sha=$(awk -v r="$rel" '
        /^SHA256 \(/ {
          s = $2
          sub(/^\(/, "", s)
          sub(/\)$/, "", s)
          if (s == r) { print $4; exit }
        }
      ' "$distinfo_file")
    fi
    if [ -z "$expected_sha" ] && [ "$allow_unverified" != 1 ]; then
      die "no SHA256 entry for '$rel' in $distinfo_file"
    fi

    if [ -n "$expected_sha" ] && [ -f "$dest" ] && [ "$(sha256 -q "$dest")" = "$expected_sha" ]; then
      continue
    fi

    mkdir -p "$(dirname -- "$dest")"
    tmp="${dest}.tmp.$$"
    rm -f -- "$tmp"

    if [ "$source_kind" = "gh_archive" ]; then
      log "pre-fetching VaultBSD archive $rel ($gh_project @ $gh_tagname)"
      fetched=0
      for url in \
        "https://codeload.github.com/VaultBSD/${gh_project}/tar.gz/${gh_tagname}" \
        "https://github.com/VaultBSD/${gh_project}/archive/${gh_tagname}.tar.gz"
      do
        if printf 'header = "Authorization: Bearer %s"\n' "$PORTS_REPO_TOKEN" | \
            curl -fsSL --config - -o "$tmp" "$url"; then
          fetched=1
          break
        fi
        rm -f -- "$tmp"
      done
      [ "$fetched" -eq 1 ] || die "failed to fetch $rel from VaultBSD/$gh_project ($gh_tagname)"
    else
      log "pre-fetching VaultBSD release asset $rel (VaultBSD/$rel_repo @ $rel_tag)"
      meta=$(printf 'header = "Authorization: Bearer %s"\n' "$PORTS_REPO_TOKEN" | \
        curl -fsSL --config - -H "Accept: application/vnd.github+json" \
          "https://api.github.com/repos/VaultBSD/${rel_repo}/releases/tags/${rel_tag}") || \
        die "failed to query release VaultBSD/${rel_repo}@${rel_tag}"
      asset_api_url=$(printf '%s' "$meta" | find_release_asset_api_url "$df")
      [ -n "$asset_api_url" ] || die "asset '$df' not found in VaultBSD/${rel_repo}@${rel_tag}"
      printf 'header = "Authorization: Bearer %s"\n' "$PORTS_REPO_TOKEN" | \
        curl -fsSL --config - -H "Accept: application/octet-stream" -o "$tmp" "$asset_api_url" || {
        rm -f -- "$tmp"
        die "failed to download asset '$df' from VaultBSD/${rel_repo}@${rel_tag}"
      }
    fi

    if [ -n "$expected_sha" ]; then
      got_sha=$(sha256 -q "$tmp")
      if [ "$got_sha" != "$expected_sha" ]; then
        rm -f -- "$tmp"
        die "checksum mismatch for $rel (got $got_sha, expected $expected_sha)"
      fi
    fi
    chmod 0644 "$tmp"
    mv -f -- "$tmp" "$dest"
  done
}
