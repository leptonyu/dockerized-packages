#!/bin/bash
set -u

SIG='bwrap-deny-read: '
CONF="${DSH_DENY_CONF:-$HOME/.dsh/deny-read.conf}"
BWRAP="${DSH_BWRAP:-/usr/bin/bwrap}"
PYTHON="${DSH_PYTHON:-/usr/bin/python3}"

trim() { printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

expand() {
  "$PYTHON" -c 'import os,re,sys
p = sys.argv[1]
q = os.path.expanduser(os.path.expandvars(p))
if re.search(r"\$(\{)?[A-Za-z_][A-Za-z0-9_]*", q):
    sys.stderr.write("'"$SIG"'unresolved variable in %r (unset var?)\n" % p)
    sys.exit(2)
print(q)' "$1"
}

realpath_() { "$PYTHON" -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$1"; }
canon() { local e; e="$(expand "$1")" || return 1; realpath_ "$e"; }

base_paths() {
  local spec="$1" b
  local colon_mark=$'\001'
  spec="${spec//\\:/$colon_mark}"
  spec="${spec//:/$'\n'}"
  while IFS= read -r b; do
    b="$(trim "${b//$colon_mark/:}")"
    [ -n "$b" ] || { echo "${SIG}base has an empty segment: <$1>" >&2; return 1; }
    b="$(expand "$b")" || return 1
    case "$b" in
      /*) printf '%s\n' "$b" ;;
      *) echo "${SIG}base must be absolute: $b (omit base= to use the workspace root)" >&2; return 1 ;;
    esac
  done <<< "$spec"
}

profile_args=()
ws=''; bound=0; sep=0; tmpfs_tmp=0
while [ $# -gt 0 ]; do
  case "$1" in
    --) shift; sep=1; break ;;
    --unshare-pid) shift ;;
    --die-with-parent) profile_args+=("$1"); shift ;;
    --tmpfs)
      profile_args+=("$1" "${2:-}")
      [ "${2:-}" = /tmp ] && tmpfs_tmp=1
      shift 2 ;;
    --bind)
      [ -z "$ws" ] && ws="${2:-}"
      bound=1
      profile_args+=("$1" "${2:-}" "${3:-}")
      shift 3 ;;
    --ro-bind) profile_args+=("$1" "${2:-}" "${3:-}"); shift 3 ;;
    --dev|--proc) profile_args+=("$1" "${2:-}"); shift 2 ;;
    *) profile_args+=("$1"); shift ;;
  esac
done
[ "$sep" = 1 ] || { echo "${SIG}missing -- separator" >&2; exit 64; }

base_raw="${DSH_DENY_BASE:-${ws:-$PWD}}"
base_out="$(base_paths "$base_raw")" || exit 64
bases=()
while IFS= read -r b; do [ -n "$b" ] && bases+=("$b"); done <<< "$base_out"
ws_canon=''; [ -n "$ws" ] && { ws_canon="$(canon "$ws")" || exit 64; }

deny_list=()
deny_seen=$'\n'
if [ -r "$CONF" ]; then
  cur_bases=("${bases[@]}")
  while IFS= read -r raw || [ -n "$raw" ]; do
    line="$(trim "${raw%%#*}")"
    [ -n "$line" ] || continue
    case "$line" in
      base=*|base[[:space:]]*=*)
        scope_out="$(base_paths "$(trim "${line#*=}")")" || exit 64
        cur_bases=()
        while IFS= read -r b; do [ -n "$b" ] && cur_bases+=("$b"); done <<< "$scope_out"
        continue ;;
    esac
    e="$(expand "$line")" || exit 64
    for cb in "${cur_bases[@]}"; do
      case "$e" in /*) target="$e" ;; *) target="$cb/$e" ;; esac
      c="$(canon "$target")" || exit 64
      if [ -n "$ws_canon" ]; then
        case "$ws_canon" in
          "$c"|"$c"/*) echo "${SIG}deny entry $c contains the workspace root $ws_canon" >&2; exit 64 ;;
        esac
      fi
      case "$deny_seen" in *$'\n'"$c"$'\n'*) continue ;; esac
      deny_seen="$deny_seen$c"$'\n'
      deny_list+=("$c")
    done
  done < "$CONF"
fi

masks=()
for c in "${deny_list[@]}"; do
  case "$c" in
    /tmp/*) [ "$tmpfs_tmp" = 1 ] && continue ;;
  esac
  skip=0
  for d in "${deny_list[@]}"; do
    if [ "$c" != "$d" ] && [ -d "$d" ]; then
      case "$c" in "$d"/*) skip=1; break ;; esac
    fi
  done
  [ "$skip" = 1 ] && continue
  if [ -d "$c" ]; then
    masks+=("--tmpfs" "$c")
  elif [ -e "$c" ]; then
    masks+=("--ro-bind" "/dev/null" "$c")
  fi
done

if [ "${DSH_DENY_DRYRUN:-0}" = 1 ]; then
  printf 'conf:  %s\n' "$CONF"
  printf 'mode:  %s\n' "$([ "$bound" = 1 ] && echo workspace-write || echo read-only)"
  printf 'base:  %s\n' "$base_raw"
  printf 'args:'; printf ' %q' "${profile_args[@]}" "${masks[@]}" -- "$@"; printf '\n'
  exit 0
fi

exec "$BWRAP" "${profile_args[@]}" "${masks[@]}" -- "$@"
