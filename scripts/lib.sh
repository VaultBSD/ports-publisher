#!/bin/sh
# shellcheck shell=dash
# Shared helpers for VaultBSD/ports-publisher scripts (POSIX sh / FreeBSD sh / bash).

POUDRIERE_D="${POUDRIERE_D:-/usr/local/etc/poudriere.d}"
POUDRIERE_CONF="${POUDRIERE_CONF:-/usr/local/etc/poudriere.conf}"
POUDRIERE_BASEFS="${POUDRIERE_BASEFS:-/usr/local/poudriere}"
POUDRIERE_DATA="${POUDRIERE_DATA:-/usr/local/poudriere/data}"
OVERLAY_NAME="${OVERLAY_NAME:-vaultbsd_overlay}"
LOCAL_CCACHE_ROOT="${LOCAL_CCACHE_ROOT:-/var/cache/ccache-targets}"
LOCAL_DISTFILES_DIR="${LOCAL_DISTFILES_DIR:-/var/cache/distfiles-local}"
R2_ROOT_PREFIX="${R2_ROOT_PREFIX:-ports/}"
export POUDRIERE_D POUDRIERE_CONF POUDRIERE_BASEFS POUDRIERE_DATA OVERLAY_NAME LOCAL_CCACHE_ROOT LOCAL_DISTFILES_DIR R2_ROOT_PREFIX

log() {
  printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

ensure_ci_cache_healthy() {
  [ -z "${CI_CACHE_ROOT:-}" ] || return 0
  if mount -p 2>/dev/null | awk '$2 == "/var/cache/ci" && $3 == "p9fs" { found=1 } END { exit !found }'; then
    if ! ls /var/cache/ci >/dev/null 2>&1; then
      log "WARNING: /var/cache/ci (p9fs) returned error; remounting cicache"
      umount -f /var/cache/ci 2>/dev/null || true
      mount -t p9fs cicache /var/cache/ci
    fi
  fi
}

ci_cache_root() {
  if [ -n "${CI_CACHE_ROOT:-}" ]; then
    printf '%s\n' "$CI_CACHE_ROOT"
    return
  fi
  if [ -d /var/cache/ci ] && [ -w /var/cache/ci ]; then
    printf '%s\n' "/var/cache/ci"
  else
    printf '%s\n' "/var/cache/vaultbsd"
  fi
}

targets_conf_path() {
  local ports_dir="${1:-${PORTS_DIR:-}}"
  [ -n "$ports_dir" ] || die "PORTS_DIR is not set"
  printf '%s/poudriere/targets.conf\n' "$ports_dir"
}

list_targets() {
  local conf
  conf="$(targets_conf_path "${1:-}")"
  [ -f "$conf" ] || die "Missing targets.conf: $conf"
  awk '!/^[[:space:]]*(#|$)/ { print $1 }' "$conf"
}

read_target_row() {
  local target="$1"
  local conf row nf
  conf="$(targets_conf_path "${2:-}")"
  [ -f "$conf" ] || die "Missing targets.conf: $conf"
  row="$(awk -v t="$target" '!/^[[:space:]]*(#|$)/ && $1 == t { print $1, $2, $3, $4, $5, $6, $7; found=1; exit } END { if (!found) exit 1 }' "$conf")" \
    || die "Unknown target '$target' in $conf"
  nf="$(printf '%s\n' "$row" | awk '{ print NF }')"
  [ "$nf" -eq 7 ] || die "Malformed targets.conf row for '$target' (expected 7 columns, got $nf)"
  printf '%s\n' "$row"
}

target_field() {
  local target="$1"
  local col="$2"
  local ports_dir="${3:-}"
  read_target_row "$target" "$ports_dir" | awk -v c="$col" '{ print $c }'
}

target_kind()         { target_field "$1" 2 "${2:-}"; }
target_jail()         { target_field "$1" 3 "${2:-}"; }
target_base_branch()  { target_field "$1" 4 "${2:-}"; }
target_ports_branch() { target_field "$1" 5 "${2:-}"; }
target_pkg_repo()     { target_field "$1" 6 "${2:-}"; }
target_r2_prefix() {
  local raw prefix
  raw="$(target_field "$1" 7 "${2:-}")"
  prefix="${R2_ROOT_PREFIX:-ports/}"
  prefix="${prefix%/}"
  case "$raw" in
    "${prefix}/"*) printf '%s\n' "$raw" ;;
    *)             printf '%s/%s\n' "$prefix" "${raw#/}" ;;
  esac
}

target_set_name() {
  printf '%s' "$1" | tr '.-' '__'
}

ports_tree_name() {
  printf 'base_%s' "$1" | tr '.-/' '___'
}

target_mastername() {
  local target="$1"
  local ports_dir="${2:-}"
  local jail ports_branch ptname setname
  jail="$(target_jail "$target" "$ports_dir")"
  ports_branch="$(target_ports_branch "$target" "$ports_dir")"
  ptname="$(ports_tree_name "$ports_branch")"
  setname="$(target_set_name "$target")"
  printf '%s-%s-%s\n' "$jail" "$ptname" "$setname"
}

target_cache_dir() {
  printf '%s/targets/%s\n' "$(ci_cache_root)" "$1"
}

target_ccache_dir() {
  printf '%s/ccache\n' "$(target_cache_dir "$1")"
}

target_local_ccache_dir() {
  printf '%s/%s\n' "$LOCAL_CCACHE_ROOT" "$1"
}

target_packages_dir() {
  printf '%s/packages\n' "$(target_cache_dir "$1")"
}

target_packagesite_dir() {
  printf '%s/packagesite\n' "$(target_cache_dir "$1")"
}

ensure_target_cache_dirs() {
  local target="$1"
  mkdir -p \
    "$(target_ccache_dir "$target")" \
    "$(target_packages_dir "$target")/All" \
    "$(target_packagesite_dir "$target")"
}

print_pkglist() {
  local target="$1"
  local ports_dir="${2:-${PORTS_DIR:-}}"
  local kind pkglist_file

  if [ -n "${PORT_FILTER:-}" ]; then
    printf '%s\n' "$PORT_FILTER" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$'
    return 0
  fi

  [ -n "$ports_dir" ] || die "PORTS_DIR is not set"
  kind="$(target_kind "$target" "$ports_dir")"
  pkglist_file="${PKG_LIST:-${ports_dir}/poudriere/pkglist.${kind}}"
  if [ ! -f "$pkglist_file" ] && [ -f "${ports_dir}/poudriere/pkglist" ]; then
    pkglist_file="${ports_dir}/poudriere/pkglist"
  fi
  [ -f "$pkglist_file" ] || die "Package list not found: $pkglist_file"

  awk -v want="$target" '
    /^[[:space:]]*(#|$)/ { next }
    {
      skip = 0
      if (NF >= 2 && $2 ~ /^!/) {
        n = split(substr($2, 2), ex, ",")
        for (i = 1; i <= n; i++) if (want != "" && ex[i] == want) skip = 1
      }
      if (!skip) print $1
    }
  ' "$pkglist_file"
}

have_jail() {
  poudriere jail -l -q </dev/null 2>/dev/null | awk '{print $1}' | grep -qx "$1"
}

have_tree() {
  poudriere ports -l -q </dev/null 2>/dev/null | awk '{print $1}' | grep -qx "$1"
}

resolve_base_ports_dir() {
  local ptname="$1"
  local dir
  dir="$(poudriere ports -l -q </dev/null 2>/dev/null | awk -v p="$ptname" '$1 == p { print $NF; exit }' || true)"
  if [ -z "$dir" ]; then
    dir="${POUDRIERE_BASEFS}/ports/${ptname}"
  fi
  printf '%s\n' "$dir"
}

resolve_distfiles_cache() {
  mkdir -p "$LOCAL_DISTFILES_DIR"
  printf '%s\n' "$LOCAL_DISTFILES_DIR"
}

sync_distfiles_from_host() {
  local host_dist
  ensure_ci_cache_healthy
  host_dist="$(ci_cache_root)/distfiles"
  mkdir -p "$host_dist" "$LOCAL_DISTFILES_DIR"
  if [ -n "$(ls -A "$host_dist" 2>/dev/null || true)" ]; then
    rsync -a --ignore-existing "${host_dist}/" "${LOCAL_DISTFILES_DIR}/"
  fi
}

sync_distfiles_to_host() {
  local host_dist
  ensure_ci_cache_healthy
  host_dist="$(ci_cache_root)/distfiles"
  mkdir -p "$host_dist" "$LOCAL_DISTFILES_DIR"
  if [ -n "$(ls -A "$LOCAL_DISTFILES_DIR" 2>/dev/null || true)" ]; then
    rsync -a --ignore-existing "${LOCAL_DISTFILES_DIR}/" "${host_dist}/"
  fi
}

validate_poudriere_conf() {
  local extra_conf="${1:-}"
  if [ -f "$POUDRIERE_CONF" ]; then
    sh -e -c '. "$1"' _ "$POUDRIERE_CONF" || die "invalid $POUDRIERE_CONF"
  fi
  if [ -f "${POUDRIERE_D}/poudriere.conf" ]; then
    sh -e -c '. "$1"' _ "${POUDRIERE_D}/poudriere.conf" || die "invalid ${POUDRIERE_D}/poudriere.conf"
  fi
  if [ -n "$extra_conf" ] && [ -f "$extra_conf" ]; then
    sh -e -c '. "$1"' _ "$extra_conf" || die "invalid $extra_conf"
  fi
}

ensure_poudriere_host_conf() {
  local distfiles_dir zpool_name
  if [ -f "$POUDRIERE_CONF" ] && \
     sh -e -c '. "$1" && { [ -n "${ZPOOL:-}" ] || [ "${NO_ZFS:-}" = "yes" ]; }' _ "$POUDRIERE_CONF" >/dev/null 2>&1; then
    validate_poudriere_conf
    return 0
  fi

  distfiles_dir="$(ci_cache_root)/distfiles"
  mkdir -p "$(dirname -- "$POUDRIERE_CONF")" "$POUDRIERE_D" "$distfiles_dir" "$POUDRIERE_BASEFS"
  zpool_name=""
  if command -v zpool >/dev/null 2>&1; then
    zpool_name="$(zpool list -H -o name 2>/dev/null | head -n 1 || true)"
  fi
  {
    if [ -n "$zpool_name" ]; then
      echo "ZPOOL=$zpool_name"
      echo "ZROOTFS=/poudriere"
    else
      echo "NO_ZFS=yes"
    fi
    cat <<EOF
FREEBSD_HOST=https://download.freebsd.org
RESOLV_CONF=/etc/resolv.conf
BASEFS=${POUDRIERE_BASEFS}
DISTFILES_CACHE=${distfiles_dir}
USE_PORTLINT=no
EOF
  } > "$POUDRIERE_CONF"
  validate_poudriere_conf
}

sync_poudriere_config() {
  local target="$1"
  local ports_dir="${2:-${PORTS_DIR:-}}"
  local setname jail ccache_dir local_ccache_dir conf_file ports_make pkg_repo

  ensure_ci_cache_healthy
  ensure_target_cache_dirs "$target"
  setname="$(target_set_name "$target")"
  jail="$(target_jail "$target" "$ports_dir")"
  ccache_dir="$(target_ccache_dir "$target")"
  local_ccache_dir="$(target_local_ccache_dir "$target")"
  pkg_repo="$(target_pkg_repo "$target" "$ports_dir")"

  mkdir -p "$POUDRIERE_D" "$(ci_cache_root)/distfiles" "$LOCAL_DISTFILES_DIR" "${POUDRIERE_DATA}/cache/tmp" "$local_ccache_dir"
  for cdir in "$ccache_dir" "$local_ccache_dir"; do
    if [ ! -f "${cdir}/ccache.conf" ]; then
      cat > "${cdir}/ccache.conf" <<'CC'
max_size = 50G
compression = true
sloppiness = time_macros
CC
    fi
  done

  if [ -n "$ports_dir" ] && [ -f "${ports_dir}/poudriere/poudriere.conf" ]; then
    install -m 0644 "${ports_dir}/poudriere/poudriere.conf" "${POUDRIERE_D}/poudriere.conf"
  fi

  # Poudriere runs builds via `exec env -i`, so per-target CCACHE_DIR must be in
  # <setname>-poudriere.conf (sourced after poudriere.conf). Use ZFS local staging
  # directory because p9fs returns EINVAL under parallel ccache temp-file writes;
  # build-target.sh rsyncs to/from /var/cache/ci/targets/<target>/ccache around bulk.
  conf_file="${POUDRIERE_D}/${setname}-poudriere.conf"
  cat > "$conf_file" <<EOF
# Auto-generated by VaultBSD/ports-publisher for target: ${target} (pkg_repo=${pkg_repo})
CCACHE_DIR=${local_ccache_dir}
CCACHE_STATIC_PREFIX=/usr/local
DISTFILES_CACHE=${LOCAL_DISTFILES_DIR}
BUILD_AS_NON_ROOT=no
EOF

  ports_make="${ports_dir}/poudriere/make.conf"
  if [ -n "$ports_dir" ] && [ -f "$ports_make" ]; then
    install -m 0644 "$ports_make" "${POUDRIERE_D}/${setname}-make.conf"
    install -m 0644 "$ports_make" "${POUDRIERE_D}/${jail}-make.conf"
  fi

  validate_poudriere_conf "$conf_file"
}

resolve_freebsd_sets_spec() {
  local base_branch="$1"
  local ver base_url host_rel
  case "$base_branch" in
    releng/*)
      ver="${base_branch#releng/}-RELEASE"
      base_url="https://download.freebsd.org/releases/amd64/${ver}"
      ;;
    stable/*)
      host_rel="$(uname -r 2>/dev/null | sed 's/-p[0-9]*$//' || true)"
      case "$host_rel" in
        "${base_branch#stable/}"*-STABLE)
          ver="$host_rel"
          ;;
        *)
          ver="15.2-STABLE"
          ;;
      esac
      base_url="https://download.freebsd.org/snapshots/amd64/${ver}"
      ;;
    *)
      die "Unsupported base_branch '$base_branch' (expected releng/* or stable/*)"
      ;;
  esac
  printf '%s %s\n' "$ver" "$base_url"
}

cache_freebsd_sets() {
  local base_branch="$1"
  local spec ver base_url sets_dir manifest_tmp manifest_out archive want have
  spec="$(resolve_freebsd_sets_spec "$base_branch")"
  ver="${spec%% *}"
  base_url="${spec#* }"
  sets_dir="$(ci_cache_root)/freebsd-sets/${ver}"
  mkdir -p "$sets_dir"

  manifest_out="${sets_dir}/MANIFEST"
  manifest_tmp="${sets_dir}/.MANIFEST.upstream"
  log "Fetching MANIFEST from ${base_url}/MANIFEST" >&2
  curl -fsSL --retry 3 -o "$manifest_tmp" "${base_url}/MANIFEST"

  : > "${manifest_out}.tmp"
  for archive in base.txz lib32.txz src.txz; do
    want="$(awk -v f="$archive" '$1 == f { print $2; exit }' "$manifest_tmp")"
    if [ -z "$want" ]; then
      continue
    fi
    if [ -f "${sets_dir}/${archive}" ]; then
      have="$(sha256 -q "${sets_dir}/${archive}" 2>/dev/null || sha256sum "${sets_dir}/${archive}" | awk '{print $1}')"
      if [ "$have" = "$want" ]; then
        log "Using cached ${archive} (${ver})" >&2
        awk -v f="$archive" '$1 == f { print; exit }' "$manifest_tmp" >> "${manifest_out}.tmp"
        continue
      fi
      rm -f "${sets_dir}/${archive}"
    fi
    log "Downloading ${base_url}/${archive}" >&2
    curl -fL --retry 3 -o "${sets_dir}/${archive}.part" "${base_url}/${archive}"
    have="$(sha256 -q "${sets_dir}/${archive}.part" 2>/dev/null || sha256sum "${sets_dir}/${archive}.part" | awk '{print $1}')"
    [ "$have" = "$want" ] || die "SHA256 mismatch for ${archive} (${ver})"
    mv "${sets_dir}/${archive}.part" "${sets_dir}/${archive}"
    awk -v f="$archive" '$1 == f { print; exit }' "$manifest_tmp" >> "${manifest_out}.tmp"
  done

  mv "${manifest_out}.tmp" "$manifest_out"
  rm -f "$manifest_tmp"
  printf '%s %s\n' "$ver" "$sets_dir"
}

ensure_target_jail() {
  local jail="$1"
  local base_branch="$2"
  local cached ver sets_dir jail_mnt

  sets_dir=""
  if ! have_jail "$jail"; then
    cached="$(cache_freebsd_sets "$base_branch")"
    ver="${cached%% *}"
    sets_dir="${cached#* }"
    log "Creating poudriere jail '$jail' (${ver}) from ${sets_dir}"
    poudriere jail -c -j "$jail" -v "$ver" -a amd64 -m "url=file://${sets_dir}" </dev/null
  else
    log "Jail '$jail' already exists"
  fi

  jail_mnt="$(poudriere jail -l -q </dev/null 2>/dev/null | awk -v j="$jail" '$1 == j { print $NF; exit }' || true)"
  [ -n "$jail_mnt" ] && [ -d "$jail_mnt" ] || jail_mnt="${POUDRIERE_BASEFS}/jails/${jail}"
  if [ ! -f "${jail_mnt}/usr/src/sys/sys/param.h" ]; then
    if [ -z "$sets_dir" ]; then
      cached="$(cache_freebsd_sets "$base_branch")"
      sets_dir="${cached#* }"
    fi
    [ -f "${sets_dir}/src.txz" ] || die "Missing ${sets_dir}/src.txz needed for USES=kmod ports"
    log "Extracting src.txz into ${jail_mnt}/usr/src"
    tar --unlink -xJpf "${sets_dir}/src.txz" -C "$jail_mnt"
    [ -f "${jail_mnt}/usr/src/sys/sys/param.h" ] || die "src.txz extraction did not populate ${jail_mnt}/usr/src"
  fi
}

ensure_ports_tree() {
  local ports_branch="$1"
  local ptname="$2"
  local ports_dir
  if have_tree "$ptname"; then
    log "Ports tree '$ptname' already exists"
    return 0
  fi
  ports_dir="${POUDRIERE_BASEFS}/ports/${ptname}"
  if [ "${SHALLOW_PORTS_CLONE:-1}" = "1" ]; then
    log "Cloning shallow ports tree '$ptname' (branch ${ports_branch})"
    rm -rf -- "$ports_dir"
    mkdir -p "$(dirname -- "$ports_dir")"
    git clone --depth=1 --branch "$ports_branch" https://git.freebsd.org/ports.git "$ports_dir" </dev/null
    poudriere ports -c -p "$ptname" -m null -M "$ports_dir" </dev/null
  else
    log "Creating ports tree '$ptname' (branch ${ports_branch})"
    poudriere ports -c -p "$ptname" -m git+https -B "$ports_branch" </dev/null
  fi
}

ensure_overlay_tree() {
  local ports_dir="$1"
  [ -d "$ports_dir" ] || die "Overlay ports dir missing: $ports_dir"
  if have_tree "$OVERLAY_NAME"; then
    poudriere ports -d -k -y -p "$OVERLAY_NAME" </dev/null >/dev/null 2>&1 || true
  fi
  poudriere ports -c -p "$OVERLAY_NAME" -m null -M "$ports_dir" </dev/null
}

align_base_tree_to_pkg_repo() {
  local target="$1"
  local ports_dir="${2:-${PORTS_DIR:-}}"
  local pkg_repo ports_branch ptname jail base_branch base_ports_dir
  local abi_major site_dir cache tmp url curl_rc target_sha current_sha

  [ "${ALIGN_BASE_TREE:-${ALIGN_PORTS_TO_PKG_REPO:-1}}" = "1" ] || return 0

  pkg_repo="$(target_pkg_repo "$target" "$ports_dir")"
  ports_branch="$(target_ports_branch "$target" "$ports_dir")"
  jail="$(target_jail "$target" "$ports_dir")"
  base_branch="$(target_base_branch "$target" "$ports_dir")"
  ptname="$(ports_tree_name "$ports_branch")"
  base_ports_dir="$(resolve_base_ports_dir "$ptname")"

  if [ ! -d "${base_ports_dir}/.git" ]; then
    log "WARNING: ${base_ports_dir} is not a git checkout; skipping pkg-repo alignment"
    return 0
  fi

  abi_major="$(poudriere jail -l -q </dev/null 2>/dev/null | awk -v j="$jail" '$1 == j { split($2, v, "."); print v[1]; exit }' || true)"
  case "$abi_major" in
    ''|*[!0-9]*)
      case "$base_branch" in
        releng/*) abi_major="${base_branch#releng/}"; abi_major="${abi_major%%.*}" ;;
        stable/*) abi_major="${base_branch#stable/}"; abi_major="${abi_major%%.*}" ;;
        main)     abi_major=16 ;;
      esac
      ;;
  esac
  case "$abi_major" in
    ''|*[!0-9]*)
      log "WARNING: could not determine ABI major version for jail '$jail'; skipping pkg-repo alignment"
      return 0
      ;;
  esac

  site_dir="$(target_packagesite_dir "$target")"
  mkdir -p "$site_dir"
  cache="${site_dir}/packagesite.pkg"
  tmp="${cache}.tmp.$$"
  url="https://pkg.FreeBSD.org/FreeBSD:${abi_major}:amd64/${pkg_repo}/packagesite.pkg"

  rm -f -- "$tmp"
  curl_rc=0
  if [ -f "$cache" ]; then
    curl -fsSL -z "$cache" -o "$tmp" "$url" || curl_rc=$?
  else
    curl -fsSL -o "$tmp" "$url" || curl_rc=$?
  fi
  if [ "$curl_rc" -ne 0 ]; then
    rm -f -- "$tmp"
    log "WARNING: failed to fetch $url (rc=$curl_rc); continuing with current $ptname checkout"
    return 0
  fi
  if [ -s "$tmp" ]; then
    chmod 0644 "$tmp"
    mv -f -- "$tmp" "$cache"
  else
    rm -f -- "$tmp"
  fi
  [ -s "$cache" ] || {
    log "WARNING: empty packagesite cache $cache; continuing with current $ptname checkout"
    return 0
  }

  target_sha="$(tar -xOf "$cache" packagesite.yaml 2>/dev/null | awk '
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
  ' || true)"

  if ! printf '%s\n' "$target_sha" | grep -Eq '^[0-9a-f]{40}$'; then
    log "WARNING: could not extract valid ports_top_git_hash from $cache (got '${target_sha}'); continuing with current $ptname checkout"
    return 0
  fi

  current_sha="$(git -C "$base_ports_dir" rev-parse HEAD 2>/dev/null || true)"
  if [ "$current_sha" = "$target_sha" ]; then
    log "Base tree $ptname already aligned to FreeBSD:${abi_major}:amd64/$pkg_repo ($target_sha)"
    return 0
  fi

  log "Aligning base tree $ptname ($current_sha -> $target_sha) to FreeBSD:${abi_major}:amd64/$pkg_repo"
  if ! git -C "$base_ports_dir" cat-file -e "${target_sha}^{commit}" 2>/dev/null; then
    if ! git -C "$base_ports_dir" fetch --depth=1 origin "$target_sha" </dev/null; then
      log "WARNING: failed to fetch $target_sha for $ptname; continuing with $current_sha"
      return 0
    fi
  fi
  if ! git -C "$base_ports_dir" checkout -q -f -B "aligned-FreeBSD-${abi_major}-${pkg_repo}" "$target_sha" </dev/null; then
    log "WARNING: failed to checkout $target_sha in $base_ports_dir; continuing with $current_sha"
    return 0
  fi
}

find_release_asset_api_url() {
  local target_name="$1"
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
  local item="$1"
  local base_ports_dir="$2"
  local distfiles_cache="$3"
  local allow_unverified="${4:-0}"
  local origin flavor portdir vars
  local use_gh gh_account gh_project gh_tagname master_sites distfiles dist_subdir distinfo_file
  local df_spec df df_group source_kind rel_repo rel_tag ms ms_url ms_group rest
  local rel dest expected_sha tmp fetched url meta asset_api_url got_sha

  [ -n "${PORTS_REPO_TOKEN:-}" ] || return 0

  case "$item" in
    *@*) origin="${item%%@*}"; flavor="${item#*@}" ;;
    *)   origin="$item"; flavor="" ;;
  esac
  portdir="${PORTS_DIR}/${origin}"
  [ -d "$portdir" ] || return 0

  # shellcheck disable=SC2086
  vars="$(make -C "$portdir" PORTSDIR="$base_ports_dir" ${flavor:+FLAVOR="$flavor"} \
    -V USE_GITHUB -V GH_ACCOUNT -V GH_PROJECT -V GH_TAGNAME -V MASTER_SITES -V DISTFILES -V DIST_SUBDIR -V DISTINFO_FILE)"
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
    *)  distinfo_file="${portdir}/${distinfo_file}" ;;
  esac

  for df_spec in $distfiles; do
    case "$df_spec" in
      *:*) df="${df_spec%%:*}"; df_group="${df_spec#*:}" ;;
      *)   df="$df_spec"; df_group="" ;;
    esac

    source_kind=""
    rel_repo=""
    rel_tag=""

    if [ "$use_gh" = "yes" ] && [ "$gh_account" = "VaultBSD" ] && [ -n "$gh_project" ] && [ -n "$gh_tagname" ]; then
      case "$df" in
        "VaultBSD-${gh_project}-"*_GH0.tar.gz)
          source_kind="gh_archive"
          ;;
      esac
    fi

    if [ -z "$source_kind" ]; then
      for ms in $master_sites; do
        case "$ms" in
          *://*:*)
            case "${ms##*:}" in
              */*|'') ms_url="$ms"; ms_group="" ;;
              *)      ms_url="${ms%:*}"; ms_group="${ms##*:}" ;;
            esac
            ;;
          *) ms_url="$ms"; ms_group="" ;;
        esac
        if [ "$df_group" != "$ms_group" ]; then
          continue
        fi
        case "$ms_url" in
          https://github.com/VaultBSD/*/releases/download/*)
            rest="${ms_url#https://github.com/VaultBSD/}"
            rel_repo="${rest%%/releases/download/*}"
            rel_tag="${rest#*/releases/download/}"
            rel_tag="${rel_tag%/}"
            if [ -n "$rel_repo" ] && [ -n "$rel_tag" ]; then
              source_kind="gh_release"
              break
            fi
            ;;
        esac
      done
    fi

    [ -n "$source_kind" ] || continue

    rel="${dist_subdir:+$dist_subdir/}${df}"
    dest="${distfiles_cache}/${rel}"
    expected_sha=""
    if [ -f "$distinfo_file" ]; then
      expected_sha="$(awk -v r="$rel" '
        /^SHA256 \(/ {
          s = $2
          sub(/^\(/, "", s)
          sub(/\)$/, "", s)
          if (s == r) { print $4; exit }
        }
      ' "$distinfo_file")"
    fi
    if [ -z "$expected_sha" ] && [ "$allow_unverified" != "1" ]; then
      die "no SHA256 entry for '$rel' in $distinfo_file"
    fi

    if [ -n "$expected_sha" ] && [ -f "$dest" ] && [ "$(sha256 -q "$dest" 2>/dev/null || sha256sum "$dest" | awk '{print $1}')" = "$expected_sha" ]; then
      continue
    fi

    mkdir -p "$(dirname -- "$dest")"
    tmp="${dest}.tmp.$$"
    rm -f -- "$tmp"

    if [ "$source_kind" = "gh_archive" ]; then
      log "Pre-fetching VaultBSD archive $rel ($gh_project @ $gh_tagname)"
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
      log "Pre-fetching VaultBSD release asset $rel (VaultBSD/$rel_repo @ $rel_tag)"
      meta="$(printf 'header = "Authorization: Bearer %s"\n' "$PORTS_REPO_TOKEN" | \
        curl -fsSL --config - -H "Accept: application/vnd.github+json" \
          "https://api.github.com/repos/VaultBSD/${rel_repo}/releases/tags/${rel_tag}")" || \
        die "failed to query release VaultBSD/${rel_repo}@${rel_tag}"
      asset_api_url="$(printf '%s' "$meta" | find_release_asset_api_url "$df")"
      [ -n "$asset_api_url" ] || die "asset '$df' not found in VaultBSD/${rel_repo}@${rel_tag}"
      printf 'header = "Authorization: Bearer %s"\n' "$PORTS_REPO_TOKEN" | \
        curl -fsSL --config - -H "Accept: application/octet-stream" -o "$tmp" "$asset_api_url" || {
        rm -f -- "$tmp"
        die "failed to download asset '$df' from VaultBSD/${rel_repo}@${rel_tag}"
      }
    fi

    if [ -n "$expected_sha" ]; then
      got_sha="$(sha256 -q "$tmp" 2>/dev/null || sha256sum "$tmp" | awk '{print $1}')"
      if [ "$got_sha" != "$expected_sha" ]; then
        rm -f -- "$tmp"
        die "checksum mismatch for $rel (got $got_sha, expected $expected_sha)"
      fi
    fi
    chmod 0644 "$tmp"
    mv -f -- "$tmp" "$dest"
  done
}
