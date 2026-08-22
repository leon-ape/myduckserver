#!/usr/bin/env bash
set -Eeuo pipefail

# Usage: EXPECTED_DIGEST=sha256:... ./task23-image-acceptance.sh
: "${IMAGE_REPO:=apecloud/myduckserver}"
: "${VERSION_TAG:=v0.1.0-dev.20260822.2}"
: "${REVISION_TAG:=sha-80214326}"
: "${EXPECTED_REVISION:=80214326eee434b9d06241c697d98e27016539d6}"
: "${EXPECTED_DIGEST:?set EXPECTED_DIGEST to the published manifest digest}"

version_ref="${IMAGE_REPO}:${VERSION_TAG}"
revision_ref="${IMAGE_REPO}:${REVISION_TAG}"

run_id="task23-${RANDOM}-${RANDOM}"
data_dir="$(mktemp -d "${TMPDIR:-/tmp}/${run_id}.data.XXXXXX")"
init_dir="$(mktemp -d "${TMPDIR:-/tmp}/${run_id}.init.XXXXXX")"
container="${run_id}"
chmod 0777 "$data_dir"
chmod 0755 "$init_dir"

cleanup() {
  docker rm -f "$container" >/dev/null 2>&1 || true
  rm -rf "$data_dir" "$init_dir"
}
on_exit() {
  status=$?
  if (( status != 0 )); then
    echo "Container log (failure status $status):" >&2
    docker logs "$container" >&2 || true
  fi
  cleanup
  exit "$status"
}
trap on_exit EXIT

mysql_init="$init_dir/mysql.sql"
postgres_init="$init_dir/postgres.sql"
cat >"$mysql_init" <<'SQL'
CREATE DATABASE IF NOT EXISTS task23_mysql;
CREATE TABLE IF NOT EXISTS task23_mysql.init_probe (id INT PRIMARY KEY, marker VARCHAR(32));
INSERT IGNORE INTO task23_mysql.init_probe VALUES (1, 'mysql-init');
SQL
cat >"$postgres_init" <<'SQL'
CREATE TABLE IF NOT EXISTS public.task23_init_probe (id INT PRIMARY KEY, marker TEXT);
INSERT INTO public.task23_init_probe VALUES (1, 'postgres-init') ON CONFLICT (id) DO NOTHING;
SQL
chmod 0644 "$mysql_init" "$postgres_init"

echo "Pulling $version_ref and $revision_ref"
docker pull "$version_ref" >/dev/null
docker pull "$revision_ref" >/dev/null

version_repo_digest="$(docker image inspect "$version_ref" --format '{{index .RepoDigests 0}}')"
revision_repo_digest="$(docker image inspect "$revision_ref" --format '{{index .RepoDigests 0}}')"
version_digest="${version_repo_digest##*@}"
revision_digest="${revision_repo_digest##*@}"
printf 'version_ref=%s\nrevision_ref=%s\nversion_digest=%s\nrevision_digest=%s\n' \
  "$version_ref" "$revision_ref" "$version_digest" "$revision_digest"
if [[ "$version_digest" != "$EXPECTED_DIGEST" || "$revision_digest" != "$EXPECTED_DIGEST" || "$version_digest" != "$revision_digest" ]]; then
  echo "FAIL: immutable labels do not share expected digest $EXPECTED_DIGEST" >&2
  exit 1
fi

manifest_json="$(docker buildx imagetools inspect "$version_ref" --raw)"
manifest_count="$(jq '.manifests | length' <<<"$manifest_json")"
platforms="$(jq -r '[.manifests[].platform | "\(.os)/\(.architecture)"] | sort | join("\n")' <<<"$manifest_json")"
subdigests="$(jq -r '.manifests[] | "\(.platform.os)/\(.platform.architecture)=\(.digest)"' <<<"$manifest_json")"
printf 'manifest_count=%s\nmanifest_platforms=%s\n' "$manifest_count" "$platforms"
printf 'manifest_subdigests=%s\n' "$subdigests"
if [[ "$manifest_count" != "2" || "$platforms" != $'linux/amd64\nlinux/arm64' ]]; then
  echo "FAIL: manifest must contain exactly linux/amd64 and linux/arm64" >&2
  exit 1
fi
echo "PASS: immutable digests and exact two-platform manifest"

version_label="$(docker image inspect "$version_ref" --format '{{index .Config.Labels "org.opencontainers.image.version"}}')"
revision_label="$(docker image inspect "$version_ref" --format '{{index .Config.Labels "org.opencontainers.image.revision"}}')"
printf 'oci_version=%s\noci_revision=%s\n' "$version_label" "$revision_label"
[[ "$version_label" == "$VERSION_TAG" ]]
[[ "$revision_label" == "$EXPECTED_REVISION" ]]
echo "PASS: OCI version/revision labels"

image_ref="$version_ref"

docker run -d --name "$container" \
  -p 0:3306 -p 0:5432 \
  -v "$data_dir:/home/admin/data" \
  -v "$mysql_init:/docker-entrypoint-initdb.d/mysql/task23.sql:ro" \
  -v "$postgres_init:/docker-entrypoint-initdb.d/postgres/task23.sql:ro" \
  "$image_ref" >/dev/null

mysql() {
  docker exec "$container" mysqlsh --sql --host 127.0.0.1 --port 3306 --user root --no-password --result-format=tabbed --execute "$1" | tail -n 1
}
postgres() {
  docker exec "$container" env PGPASSWORD= psql -h 127.0.0.1 -p 5432 -U postgres -d myduck -X -A -t -c "$1"
}

for _ in $(seq 1 60); do
  if mysql 'SELECT 1' >/dev/null 2>&1 && postgres 'SELECT 1' >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
mysql 'SELECT 1' >/dev/null
postgres 'SELECT 1' >/dev/null
echo "PASS: MySQL/Postgres startup and basic query"

[[ "$(mysql 'SELECT COUNT(*) FROM task23_mysql.init_probe')" == "1" ]]
[[ "$(postgres 'SELECT COUNT(*) FROM public.task23_init_probe')" =~ ^[[:space:]]*1[[:space:]]*$ ]]
echo "PASS: dialect-specific initialization scripts"

mysql 'CREATE TABLE task23_mysql.runtime_probe (id INT PRIMARY KEY, marker VARCHAR(32))'
mysql "INSERT INTO task23_mysql.runtime_probe VALUES (1, 'mysql-runtime')"
postgres 'CREATE TABLE public.task23_runtime_probe (id INT PRIMARY KEY, marker TEXT)'
postgres "INSERT INTO public.task23_runtime_probe VALUES (1, 'postgres-runtime')"
[[ "$(mysql 'SELECT COUNT(*) FROM task23_mysql.runtime_probe')" == "1" ]]
[[ "$(postgres 'SELECT COUNT(*) FROM public.task23_runtime_probe')" =~ ^[[:space:]]*1[[:space:]]*$ ]]
echo "PASS: MySQL/Postgres read-write queries"

docker stop "$container" >/dev/null
docker rm "$container" >/dev/null
docker run -d --name "$container" \
  -p 0:3306 -p 0:5432 \
  -v "$data_dir:/home/admin/data" \
  "$image_ref" >/dev/null
for _ in $(seq 1 60); do
  if mysql 'SELECT 1' >/dev/null 2>&1 && postgres 'SELECT 1' >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
mysql 'SELECT 1' >/dev/null
postgres 'SELECT 1' >/dev/null
[[ "$(mysql 'SELECT COUNT(*) FROM task23_mysql.runtime_probe')" == "1" ]]
[[ "$(postgres 'SELECT COUNT(*) FROM public.task23_runtime_probe')" =~ ^[[:space:]]*1[[:space:]]*$ ]]
[[ "$(mysql 'SELECT COUNT(*) FROM task23_mysql.init_probe')" == "1" ]]
[[ "$(postgres 'SELECT COUNT(*) FROM public.task23_init_probe')" =~ ^[[:space:]]*1[[:space:]]*$ ]]
echo "PASS: mounted data survives restart"

echo "PASS: task #23 image acceptance"
