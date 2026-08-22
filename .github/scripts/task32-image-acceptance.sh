#!/usr/bin/env bash
set -Eeuo pipefail

: "${IMAGE_REPO:=apecloud/myduckserver}"
: "${VERSION_TAG:=v0.1.0-dev.20260822.3}"
: "${REVISION_TAG:=sha-c96fe909}"
: "${EXPECTED_DIGEST:?set EXPECTED_DIGEST}"
: "${EXPECTED_AMD64_DIGEST:?set EXPECTED_AMD64_DIGEST}"
: "${EXPECTED_ARM64_DIGEST:?set EXPECTED_ARM64_DIGEST}"
: "${EXPECTED_SOURCE:=https://github.com/apecloud/myduckserver}"
: "${EXPECTED_REVISION:=c96fe9096e99a1df1f24123e75f3791221203e7b}"
: "${BASELINE_TAG:=v0.1.0-dev.20260822.2}"
: "${EXPECTED_BASELINE_DIGEST:?set EXPECTED_BASELINE_DIGEST}"
: "${LATEST_TAG:=latest}"
: "${EXPECTED_LATEST_DIGEST:?set EXPECTED_LATEST_DIGEST}"
: "${PUBLISH_RUN_ID:=32575765367}"
: "${PUBLISH_ARTIFACT_ID:=9476617938}"
: "${TASK32_EVIDENCE_DIR:=task32-evidence}"

version_ref="${IMAGE_REPO}:${VERSION_TAG}"
revision_ref="${IMAGE_REPO}:${REVISION_TAG}"
baseline_ref="${IMAGE_REPO}:${BASELINE_TAG}"
latest_ref="${IMAGE_REPO}:${LATEST_TAG}"
image_ref="${IMAGE_REPO}@${EXPECTED_DIGEST}"

mkdir -p "$TASK32_EVIDENCE_DIR"
evidence_dir="$(cd "$TASK32_EVIDENCE_DIR" && pwd)"
run_id="task32-${GITHUB_RUN_ID:-local}-${RANDOM}"
data_dir="$(mktemp -d "${TMPDIR:-/tmp}/${run_id}.data.XXXXXX")"
init_dir="$(mktemp -d "${TMPDIR:-/tmp}/${run_id}.init.XXXXXX")"
container="$run_id"
chmod 0777 "$data_dir"
chmod 0755 "$init_dir"

cleanup() {
  docker rm -f "$container" >/dev/null 2>&1 || true
  rm -rf "$data_dir" "$init_dir"
}

on_exit() {
  status=$?
  set +e
  if docker inspect "$container" >/dev/null 2>&1; then
    docker logs "$container" >"$evidence_dir/container-on-exit.log" 2>&1
  fi
  if (( status != 0 )); then
    echo "FAIL: task #32 acceptance exited with status $status" >&2
    if [[ -s "$evidence_dir/container-on-exit.log" ]]; then
      echo "Container log preserved in the evidence artifact." >&2
    fi
  fi
  cleanup
  exit "$status"
}
trap on_exit EXIT

cat >"$evidence_dir/context.txt" <<CONTEXT
image=${IMAGE_REPO}
version_tag=${VERSION_TAG}
revision_tag=${REVISION_TAG}
expected_digest=${EXPECTED_DIGEST}
expected_revision=${EXPECTED_REVISION}
publish_run_id=${PUBLISH_RUN_ID}
publish_artifact_id=${PUBLISH_ARTIFACT_ID}
github_run_id=${GITHUB_RUN_ID:-local}
fresh_data_dir=${data_dir}
CONTEXT

mysql_init="$init_dir/mysql.sql"
postgres_init="$init_dir/postgres.sql"
cat >"$mysql_init" <<'SQL'
CREATE DATABASE IF NOT EXISTS task32_mysql;
CREATE TABLE IF NOT EXISTS task32_mysql.init_probe (id INT PRIMARY KEY, marker VARCHAR(32));
INSERT IGNORE INTO task32_mysql.init_probe VALUES (1, 'mysql-init');
SQL
cat >"$postgres_init" <<'SQL'
CREATE TABLE IF NOT EXISTS public.task32_init_probe (id INT PRIMARY KEY, marker TEXT);
INSERT INTO public.task32_init_probe VALUES (1, 'postgres-init') ON CONFLICT (id) DO NOTHING;
SQL
chmod 0644 "$mysql_init" "$postgres_init"

source "$(dirname "${BASH_SOURCE[0]}")/dockerhub-manifest.sh"
pull_token="$(dockerhub_pull_token "$IMAGE_REPO")"
version_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$VERSION_TAG" "$pull_token")"
revision_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$REVISION_TAG" "$pull_token")"
baseline_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$BASELINE_TAG" "$pull_token")"
latest_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$LATEST_TAG" "$pull_token")"

printf 'version_ref=%s\nrevision_ref=%s\nversion_digest=%s\nrevision_digest=%s\n' \
  "$version_ref" "$revision_ref" "$version_digest" "$revision_digest"
if [[ "$version_digest" != "$EXPECTED_DIGEST" ||
      "$revision_digest" != "$EXPECTED_DIGEST" ||
      "$version_digest" != "$revision_digest" ]]; then
  echo "FAIL: immutable labels do not share expected digest $EXPECTED_DIGEST" >&2
  exit 1
fi
echo "PASS[identity]: immutable .3 and source-SHA labels share the expected digest"

printf 'baseline_ref=%s\nbaseline_digest=%s\nlatest_ref=%s\nlatest_digest=%s\n' \
  "$baseline_ref" "$baseline_digest" "$latest_ref" "$latest_digest"
if [[ "$baseline_digest" != "$EXPECTED_BASELINE_DIGEST" ||
      "$latest_digest" != "$EXPECTED_LATEST_DIGEST" ]]; then
  echo "FAIL: baseline .2 or latest moved" >&2
  exit 1
fi
echo "PASS[identity]: .2 and latest rollback boundaries are unchanged"

manifest_json="$(docker buildx imagetools inspect "$image_ref" --format '{{json .Manifest}}')"
image_json="$(docker buildx imagetools inspect "$image_ref" --format '{{json .Image}}')"
printf '%s\n' "$manifest_json" | jq . >"$evidence_dir/manifest.json"
printf '%s\n' "$image_json" | jq . >"$evidence_dir/image-configs.json"

jq -e \
  --arg digest "$EXPECTED_DIGEST" \
  --arg amd64 "$EXPECTED_AMD64_DIGEST" \
  --arg arm64 "$EXPECTED_ARM64_DIGEST" \
  '
    .digest == $digest and
    (.manifests | length) == 2 and
    ([.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64" and .digest == $amd64)] | length) == 1 and
    ([.manifests[] | select(.platform.os == "linux" and .platform.architecture == "arm64" and .digest == $arm64)] | length) == 1
  ' "$evidence_dir/manifest.json" >/dev/null
printf 'linux/amd64=%s\nlinux/arm64=%s\n' "$EXPECTED_AMD64_DIGEST" "$EXPECTED_ARM64_DIGEST"
echo "PASS[identity]: exact two-platform manifest and child digests"

jq -e \
  --arg source "$EXPECTED_SOURCE" \
  --arg version "$VERSION_TAG" \
  --arg revision "$EXPECTED_REVISION" \
  '
    (keys | sort) == ["linux/amd64", "linux/arm64"] and
    all(.[];
      .config.Labels["org.opencontainers.image.source"] == $source and
      .config.Labels["org.opencontainers.image.version"] == $version and
      .config.Labels["org.opencontainers.image.revision"] == $revision
    )
  ' "$evidence_dir/image-configs.json" >/dev/null
printf 'oci_source=%s\noci_version=%s\noci_revision=%s\n' \
  "$EXPECTED_SOURCE" "$VERSION_TAG" "$EXPECTED_REVISION"
echo "PASS[identity]: OCI source, version, and revision on both platforms"

jq -n \
  --arg image "$IMAGE_REPO" \
  --arg version_tag "$VERSION_TAG" \
  --arg revision_tag "$REVISION_TAG" \
  --arg digest "$EXPECTED_DIGEST" \
  --arg amd64_digest "$EXPECTED_AMD64_DIGEST" \
  --arg arm64_digest "$EXPECTED_ARM64_DIGEST" \
  --arg source "$EXPECTED_SOURCE" \
  --arg revision "$EXPECTED_REVISION" \
  --arg baseline_tag "$BASELINE_TAG" \
  --arg baseline_digest "$baseline_digest" \
  --arg latest_tag "$LATEST_TAG" \
  --arg latest_digest "$latest_digest" \
  '{
    image: $image,
    accepted: {
      version_tag: $version_tag,
      revision_tag: $revision_tag,
      digest: $digest,
      platforms: {"linux/amd64": $amd64_digest, "linux/arm64": $arm64_digest},
      source: $source,
      revision: $revision
    },
    rollback: {
      baseline_tag: $baseline_tag,
      baseline_digest: $baseline_digest,
      latest_tag: $latest_tag,
      latest_digest: $latest_digest,
      tags_mutated_by_acceptance: false
    }
  }' >"$evidence_dir/identity-and-rollback.json"

echo "Pulling immutable image $image_ref"
docker pull "$image_ref" >/dev/null

start_container() {
  docker run -d --name "$container" \
    -p 0:3306 -p 0:5432 \
    -v "$data_dir:/home/admin/data" \
    "$@" \
    "$image_ref" >/dev/null
}

mysql() {
  docker exec "$container" mysqlsh --sql --host 127.0.0.1 --port 3306 \
    --user root --no-password --result-format=tabbed --execute "$1" | tail -n 1
}

postgres() {
  docker exec "$container" env PGPASSWORD= psql -h 127.0.0.1 -p 5432 \
    -U postgres -d myduck -X -A -t -c "$1"
}

postgres_scalar() {
  postgres "$1" | tr -d '[:space:]'
}

wait_ready() {
  for _ in $(seq 1 60); do
    if mysql 'SELECT 1' >/dev/null 2>&1 && postgres 'SELECT 1' >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  mysql 'SELECT 1' >/dev/null
  postgres 'SELECT 1' >/dev/null
}

wait_initialization_ready() {
  local mysql_marker=""
  local postgres_marker=""

  for _ in $(seq 1 60); do
    mysql_marker="$(
      mysql 'SELECT marker FROM task32_mysql.init_probe WHERE id = 1' 2>/dev/null || true
    )"
    postgres_marker="$(
      postgres_scalar 'SELECT marker FROM public.task32_init_probe WHERE id = 1' 2>/dev/null || true
    )"
    if [[ "$mysql_marker" == "mysql-init" && "$postgres_marker" == "postgres-init" ]]; then
      return 0
    fi
    sleep 2
  done

  echo "FAIL: initialization markers were not readable within 120 seconds" >&2
  [[ "$(mysql 'SELECT marker FROM task32_mysql.init_probe WHERE id = 1')" == "mysql-init" ]]
  [[ "$(postgres_scalar 'SELECT marker FROM public.task32_init_probe WHERE id = 1')" == "postgres-init" ]]
}

assert_all_markers() {
  [[ "$(mysql 'SELECT marker FROM task32_mysql.init_probe WHERE id = 1')" == "mysql-init" ]]
  [[ "$(postgres_scalar 'SELECT marker FROM public.task32_init_probe WHERE id = 1')" == "postgres-init" ]]
  [[ "$(mysql 'SELECT marker FROM task32_mysql.runtime_probe WHERE id = 1')" == "mysql-runtime" ]]
  [[ "$(postgres_scalar 'SELECT marker FROM public.task32_runtime_probe WHERE id = 1')" == "postgres-runtime" ]]
}

start_container \
  -v "$mysql_init:/docker-entrypoint-initdb.d/mysql/task32.sql:ro" \
  -v "$postgres_init:/docker-entrypoint-initdb.d/postgres/task32.sql:ro"
wait_initialization_ready
mysql 'SELECT 1' >/dev/null
postgres 'SELECT 1' >/dev/null
echo "PASS[product]: MySQL and Postgres startup and basic queries"

[[ "$(mysql 'SELECT marker FROM task32_mysql.init_probe WHERE id = 1')" == "mysql-init" ]]
[[ "$(postgres_scalar 'SELECT marker FROM public.task32_init_probe WHERE id = 1')" == "postgres-init" ]]
echo "PASS[product]: MySQL and Postgres initialization scripts"

mysql 'CREATE TABLE task32_mysql.runtime_probe (id INT PRIMARY KEY, marker VARCHAR(32))' >/dev/null
mysql "INSERT INTO task32_mysql.runtime_probe VALUES (1, 'mysql-runtime')" >/dev/null
postgres 'CREATE TABLE public.task32_runtime_probe (id INT PRIMARY KEY, marker TEXT)' >/dev/null
postgres "INSERT INTO public.task32_runtime_probe VALUES (1, 'postgres-runtime')" >/dev/null
assert_all_markers
echo "PASS[product]: MySQL and Postgres read-write queries"

docker restart "$container" >/dev/null
wait_ready
assert_all_markers
echo "PASS[product]: fresh data survives an in-place container restart"
docker logs "$container" >"$evidence_dir/container-initial-and-restart.log" 2>&1

docker stop "$container" >/dev/null
docker rm "$container" >/dev/null
start_container
wait_ready
assert_all_markers
echo "PASS[product]: fresh data survives container removal and recreation"
docker logs "$container" >"$evidence_dir/container-recreated.log" 2>&1

cat "$evidence_dir/container-initial-and-restart.log" \
  "$evidence_dir/container-recreated.log" >"$evidence_dir/container-combined.log"
forbidden_log_re='mysql_rand|panic|fatal|((restart|backup).*(error|failed|failure)|(error|failed|failure).*(restart|backup))'
if grep -Ein "$forbidden_log_re" "$evidence_dir/container-combined.log" \
  >"$evidence_dir/forbidden-log-markers.txt"; then
  echo "FAIL: server logs contain mysql_rand, fatal, or Restart/backup lifecycle error markers" >&2
  exit 1
fi
rm -f "$evidence_dir/forbidden-log-markers.txt"
echo "PASS[product]: logs contain no mysql_rand or Restart/backup lifecycle error markers"

post_pull_token="$(dockerhub_pull_token "$IMAGE_REPO")"
post_version_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$VERSION_TAG" "$post_pull_token")"
post_revision_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$REVISION_TAG" "$post_pull_token")"
post_baseline_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$BASELINE_TAG" "$post_pull_token")"
post_latest_digest="$(dockerhub_manifest_digest "$IMAGE_REPO" "$LATEST_TAG" "$post_pull_token")"
if [[ "$post_version_digest" != "$EXPECTED_DIGEST" ||
      "$post_revision_digest" != "$EXPECTED_DIGEST" ||
      "$post_baseline_digest" != "$EXPECTED_BASELINE_DIGEST" ||
      "$post_latest_digest" != "$EXPECTED_LATEST_DIGEST" ]]; then
  echo "FAIL: a release or rollback tag moved during acceptance" >&2
  exit 1
fi
echo "PASS[identity]: .3, source-SHA, .2, and latest are unchanged after acceptance"

cat >"$evidence_dir/classification.txt" <<'COUNTS'
identity: 5 PASS / 0 SKIP / 0 FAIL
product: 6 PASS / 0 SKIP / 0 FAIL
total: 11 PASS / 0 SKIP / 0 FAIL
COUNTS
cat "$evidence_dir/classification.txt"

cat >"$evidence_dir/summary.md" <<SUMMARY
# Task 32 DuckDB v1.5.5 Image Acceptance

- Acceptance run: ${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-leon-ape/myduckserver}/actions/runs/${GITHUB_RUN_ID:-local}
- Publication run: https://github.com/apecloud/myduckserver/actions/runs/${PUBLISH_RUN_ID}
- Publication artifact: ${PUBLISH_ARTIFACT_ID}
- Accepted image: ${image_ref}
- Tags: ${version_ref}, ${revision_ref}
- Platforms: linux/amd64=${EXPECTED_AMD64_DIGEST}, linux/arm64=${EXPECTED_ARM64_DIGEST}
- OCI source: ${EXPECTED_SOURCE}
- OCI revision: ${EXPECTED_REVISION}
- Classification: identity 5 PASS / 0 SKIP / 0 FAIL; product 6 PASS / 0 SKIP / 0 FAIL
- Rollback target: ${baseline_ref}@${EXPECTED_BASELINE_DIGEST}
- Latest unchanged: ${latest_ref}@${EXPECTED_LATEST_DIGEST}
- Acceptance mutations: none
SUMMARY
echo "PASS: task #32 DuckDB v1.5.5 image acceptance"
