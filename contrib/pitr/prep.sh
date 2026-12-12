#!/usr/bin/env bash
# Connection material for the PITR units of a CNPG-managed PostgreSQL cluster, run as root before each start (ExecStartPre=+): it needs
# the cluster's kubeconfig, which the unit's own account may not read.
# It reads, never creates, a credential: the client certificate of CNPG's built-in replication role `streaming_replica` (Secret
# <cluster>-replication, made and renewed by the operator) and the cluster's CA bundle (ConfigMap PGCA_CONFIGMAP, default
# cluster-ca-bundle). The pg_hba rule that admits them is CNPG's own `hostssl replication streaming_replica all cert`; no rule, role or password is added.
# The address is the primary pod's IP, read at every start: the node reaches its local pods directly (Cilium allow-localhost), so no Service, no DNS
# and no policy hop is involved; a pod that came back with a new IP is found by the next start of the unit.
# sslmode verify-ca, not verify-full: the pod IP is not a name of the cluster's certificate; the chain is still checked against the CA bundle.
# Environment: PITR_OWNER (the account of the main process), RUNTIME_DIRECTORY (systemd), KUBECONFIG, PGNS (the namespace, default dbs), PGCLUSTER (the cluster's name, required), PGCA_CONFIGMAP (the CA bundle's ConfigMap, default cluster-ca-bundle).
# Argument: the application_name suffix (walrecv | base).
set -euo pipefail
umask 077
name=${1:?usage: prep.sh walrecv|base}
run=${RUNTIME_DIRECTORY:?RUNTIME_DIRECTORY is not set}; owner=${PITR_OWNER:?PITR_OWNER is not set}
ns=${PGNS:-dbs}; cluster=${PGCLUSTER:?PGCLUSTER is not set}; ca_map=${PGCA_CONFIGMAP:-cluster-ca-bundle}
k() { kubectl --request-timeout=20s -n "$ns" "$@"; }

ip=$(k get pod -l "cnpg.io/cluster=$cluster,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].status.podIP}')
case $ip in ''|*[!0-9.]*) echo "FAIL no primary pod address for $cluster (got '$ip')" >&2; exit 1 ;; esac
k get secret "$cluster-replication" -o jsonpath='{.data.tls\.crt}' | base64 -d > "$run/client.crt"
k get secret "$cluster-replication" -o jsonpath='{.data.tls\.key}' | base64 -d > "$run/client.key"
k get configmap "$ca_map" -o jsonpath='{.data.ca\.crt}' > "$run/ca.crt"
for f in client.crt client.key ca.crt; do [ -s "$run/$f" ] || { echo "FAIL $f is empty" >&2; exit 1; }; done
printf 'host=%s port=5432 user=streaming_replica sslmode=verify-ca sslcert=%s/client.crt sslkey=%s/client.key sslrootcert=%s/ca.crt application_name=pitr-%s\n' \
  "$ip" "$run" "$run" "$run" "$name" > "$run/conninfo"
chown "$owner:$owner" "$run/client.crt" "$run/client.key" "$run/ca.crt" "$run/conninfo"
chmod 0600 "$run/client.key"
