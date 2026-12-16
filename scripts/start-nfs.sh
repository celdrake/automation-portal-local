#!/bin/bash
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$TASK_ROOT"
if [ "${PORTAL_ENV_LOADED:-0}" != 1 ] && [ -f .env ]; then
  set -a
  source .env
  set +a
fi
export AAP_MOCK
AAP_MOCK="$(node --input-type=module -e 'import {usesAapMock} from "./scripts/nfs-composition.mjs"; console.log(usesAapMock() ? "1" : "0")')"
COMPOSE_PROFILES=""
if [ "$AAP_MOCK" = 1 ]; then COMPOSE_PROFILES=mock; fi
export COMPOSE_PROFILES
# Resolve before exports or writes; reject invalid/conflicting selections early.
selected_plugins="$(node scripts/nfs-composition.mjs)"
compose_overlay="$(node --input-type=module -e 'import {resolveProfile,profilePaths} from "./scripts/nfs-composition.mjs"; console.log(profilePaths(resolveProfile()).compose)')"
if [ "${SKIP_EXPORT:-0}" != 1 ]; then
for item in $selected_plugins; do
  name="${item##*/}"
  if [ -n "${EXPORT_PLUGINS:-}" ]; then
    case " $EXPORT_PLUGINS " in *" $name "*) ;; *) continue ;; esac
  fi
  workspace="${item%/*}"
  if [ "$workspace" = "flightctl-aap-portal-plugin" ]; then
    source_dir="$FLIGHTCTL_AAP_PORTAL_PLUGIN_REPO/plugins/$name"
  else
    source_dir="$PLUGIN_REPO/workspaces/$workspace/plugins/$name"
  fi
  echo "Exporting $name (log: /tmp/anstrat-rhdh-export-$name.log)"
  (
    cd "$source_dir"
    # These backend closures consume SDK contracts through embedded libraries.
    # Embed the checkout's contracts explicitly instead of resolving an npm copy.
    set -- --clean
    case "$name" in
      automation-content-backend|catalog-backend-module-automation-content|scaffolder-backend-module-content-development)
        set -- "$@" --embed-package @ansible/portal-extension-common ;;
    esac
    NODE_TLS_REJECT_UNAUTHORIZED=1 yarn run export-dynamic "$@"
  ) > "/tmp/anstrat-rhdh-export-$name.log" 2>&1 || { tail -40 "/tmp/anstrat-rhdh-export-$name.log"; exit 1; }
done
fi
node scripts/prepare-nfs.mjs
node scripts/check-nfs-parity.mjs
if [ "${NFS_PREPARE_ONLY:-0}" = 1 ]; then
  echo 'Native configuration prepared and parity checked; no services changed.'
  exit 0
fi
if [ "${NFS_PACKAGE_MODE:-workspace}" = packed ]; then
  node scripts/pack-nfs.mjs
fi
make _env-files _overlays AAP_MOCK="$AAP_MOCK"
cd rhdh-local
# Podman refuses to remove RHDH while Lightspeed Core still shares its network.
# NFS does not use Lightspeed, so only remove this checkout's stopped container.
for container in lightspeed-core rhdh rhdh-plugins-installer; do
  if podman container exists "$container"; then
    container_directory="$(podman inspect "$container" --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}')"
    test "$container_directory" = "$TASK_ROOT/rhdh-local" || {
      echo "Refusing to replace $container owned by $container_directory" >&2
      exit 1
    }
    if [ "$container" = lightspeed-core ]; then
      container_status="$(podman inspect "$container" --format '{{.State.Status}}')"
      test "$container_status" = exited || {
        echo "Refusing to replace rhdh while lightspeed-core is $container_status; stop Lightspeed Core first." >&2
        exit 1
      }
    fi
  fi
done
# Recreate only this checkout's app/installer and a stopped Lightspeed dependent;
# never remove the database/mock containers or any volumes.
for container in lightspeed-core rhdh rhdh-plugins-installer; do
  if podman container exists "$container"; then
    podman rm --force "$container"
  fi
done
podman compose \
  -f compose.yaml \
  -f compose.portal.yaml \
  -f compose.lightspeed-disabled.override.example.yaml \
  -f "../$compose_overlay" \
  up -d --no-recreate db
# The mock is stateless and must pick up changed OAuth settings. Do not let
# Compose's dependency traversal recreate the persistent database container.
set -- install-dynamic-plugins
if [ "$AAP_MOCK" = 1 ]; then set -- aap-mock "$@"; fi
podman compose \
  -f compose.yaml \
  -f compose.portal.yaml \
  -f compose.lightspeed-disabled.override.example.yaml \
  -f "../$compose_overlay" \
  up -d --no-deps "$@"
installer_status="$(podman wait rhdh-plugins-installer)"
test "$installer_status" = 0 || { echo "Plugin installer failed with exit $installer_status"; exit 1; }
node "$TASK_ROOT/scripts/refresh-nfs-cache.mjs"
# Prerequisites were started above and the installer already exited successfully.
# Dependency traversal here would run it again and overwrite refreshed metadata.
podman compose \
  -f compose.yaml \
  -f compose.portal.yaml \
  -f compose.lightspeed-disabled.override.example.yaml \
  -f "../$compose_overlay" \
  up -d --no-deps --no-recreate rhdh
