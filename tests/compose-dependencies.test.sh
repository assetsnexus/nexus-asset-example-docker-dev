#!/usr/bin/env bash
# Unit test for the compose dependency invariants that keep the asset node
# startable:
#   - `anx-assets-node` must not be blocked by an unhealthy Redis (only Mongo
#     is a hard gate);
#   - `nodered` must not depend on Redis;
#   - the Redis healthcheck must handle an empty password;
#   - the inference retries Redis instead of blocking the stack.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT/docker-compose.yml" "$ROOT/docker-compose.inference.yml" <<'PY'
import sys
import yaml

main = yaml.safe_load(open(sys.argv[1]))
inf = yaml.safe_load(open(sys.argv[2]))

node = main["services"]["anx-assets-node"]
deps = node.get("depends_on", {})
assert deps["redis"]["condition"] == "service_started", deps["redis"]
assert deps["mongodb"]["condition"] == "service_healthy", deps["mongodb"]

nodered_deps = main["services"]["nodered"].get("depends_on", [])
assert "redis" not in str(nodered_deps), nodered_deps

healthcheck = str(main["services"]["redis"]["healthcheck"]["test"])
assert "REDIS_PASSWORD" in healthcheck, healthcheck
assert "redis-cli ping" in healthcheck, healthcheck

inf_deps = inf["services"]["anx-inference"]["depends_on"]
assert inf_deps["redis"]["condition"] == "service_started", inf_deps["redis"]

print("compose dependency invariants OK")
PY
