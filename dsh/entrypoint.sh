#!/bin/sh
set -eu

mkdir -p "$HOME/.dsh" "$HOME/.agents" 2>/dev/null || true

if [ -n "${DSH_INIT_SCRIPT:-}" ] && [ -x "$DSH_INIT_SCRIPT" ]; then
  "$DSH_INIT_SCRIPT" || true
fi

HOST_DENY="$HOME/.dsh/.host-deny-read.conf"
if [ -r "$HOST_DENY" ]; then
  {
    cat "$HOST_DENY"
    printf '\n# container clone paths\nbase = ~/.dsh\n.credentials.yaml\ndeny-read.conf\n.host-deny-read.conf\nconfig\nstorages\nsessions\nlogs\n'
  } > "$HOME/.dsh/deny-read.conf"
fi

ip="$(node -e 'const os=require("node:os");const iface=Object.values(os.networkInterfaces()).flat().find((a)=>a&&a.family==="IPv4"&&!a.internal);if(!iface){console.error("no non-loopback IPv4 interface");process.exit(1)}console.log(iface.address)')"
port="${DSH_PORT:-3080}"

set -- dsh --profile "${DSH_PROFILE:-web}"
if [ -f /usr/local/share/dsh-container.patch.yml ]; then
  set -- "$@" --patch /usr/local/share/dsh-container.patch.yml
fi
set -- "$@" --no-open --host "$ip" --port "$port"

if [ -n "${DSH_TRUSTED_HOST:-}" ]; then
  old_ifs=$IFS
  IFS=','
  for host in $DSH_TRUSTED_HOST; do
    IFS=$old_ifs
    [ -n "$host" ] && set -- "$@" --trusted-host "$host"
  done
  IFS=$old_ifs
fi

if [ -n "${DSH_PUBLIC_URL:-}" ]; then
  set -- "$@" --public-url "$DSH_PUBLIC_URL"
fi

exec "$@"
