#!/bin/bash
# Readiness: coordinator answers a query / every primary on this host accepts connections.
source /etc/whpg-env.sh
if [[ $1 == coordinator ]]; then
  [[ -f /data/.whpg-initialized ]] || exit 1
  exec psql -XAtqd postgres -c 'select 1'
fi
for ((i = 0; i < PRIMARIES_PER_HOST; i++)); do
  pg_isready -q -h 127.0.0.1 -p $((6000 + i)) || exit 1
done
