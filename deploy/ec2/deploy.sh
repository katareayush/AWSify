#!/usr/bin/env bash
# Runs on the EC2 host. GitHub Actions reaches this through a restricted SSH key.
set -euo pipefail

service="${1:-}"
case "$service" in
  awsify|scrolt-web|scrolt-api) ;;
  *) echo "usage: deploy.sh {awsify|scrolt-web|scrolt-api}" >&2; exit 2 ;;
esac

exec 9>/opt/stack/deploy.lock
flock -x 9
cd /opt/stack
compose=(docker compose -f compose.yml)

update_repo() {
  local dir="$1"
  git -C "$dir" fetch --depth=1 origin main
  git -C "$dir" reset --hard FETCH_HEAD
}

healthy() {
  local name="$1" url="$2"
  for _ in $(seq 1 30); do
    if [ -z "$url" ]; then
      if "${compose[@]}" exec -T "$name" node -e 'process.exit(0)' >/dev/null 2>&1; then
        return 0
      fi
    else
      if "${compose[@]}" exec -T "$name" node -e \
        'fetch(process.argv[1]).then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))' \
        "$url" >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 2
  done
  "${compose[@]}" logs --tail=60 "$name" >&2
  return 1
}

release_service() {
  local name="$1" url="$2" image="$3"
  local previous=""
  previous="$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)"
  "${compose[@]}" build "$name"
  if [ "$name" = awsify-api ]; then
    "${compose[@]}" run --rm --no-deps awsify-api sh -lc \
      'cd /repo/packages/database && pnpm exec prisma migrate deploy'
  elif [ "$name" = scrolt-api ]; then
    "${compose[@]}" run --rm --no-deps scrolt-api node dist/scripts/migrate.js
  fi
  "${compose[@]}" up -d --no-build --force-recreate "$name"
  if ! healthy "$name" "$url"; then
    if [ -n "$previous" ]; then
      echo "Health check failed; restoring previous image for $name" >&2
      docker tag "$previous" "$image"
      "${compose[@]}" up -d --no-build --force-recreate "$name"
    fi
    exit 1
  fi
}

case "$service" in
  awsify)
    update_repo /opt/awsify/repo
    release_service awsify-api http://127.0.0.1:4000/v1/health awsify-api:live
    release_service awsify-web http://127.0.0.1:3000/ awsify-web:live
    release_service awsify-worker '' awsify-worker:live
    ;;
  scrolt-web)
    GIT_SSH_COMMAND='ssh -i /home/ubuntu/.ssh/scrolt_deploy -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes' \
      update_repo /opt/scrolt/frontend
    release_service scrolt-web http://127.0.0.1:3000/ scrolt-frontend:live
    ;;
  scrolt-api)
    update_repo /opt/scrolt/backend
    release_service scrolt-api http://127.0.0.1:4000/health/ready scrolt-backend:live
    ;;
esac

docker image prune -f >/dev/null
echo "Deployed $service successfully"
