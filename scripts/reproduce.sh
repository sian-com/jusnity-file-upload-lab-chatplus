#!/usr/bin/env bash
# 脆弱性のある構成 main の構造を、手元の 127.0.0.1 だけで確かめるスクリプト。
# 第三者が管理するシステムには決して実行しないでください。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18580}"
DIRECT_PORT="${LAB_DIRECT_PORT:-18581}"
BASE_URL="http://127.0.0.1:${PORT}"
# 教材用の固定デモ担当者（db/init.sql の架空アカウント）
AUTH_A="Authorization: Bearer tok_operator_alpha"
# save_as で送る名前は実行のたびに変える（前回の残りを再現の根拠に数えないため）
PROBE_SAVE_AS="lab_probe_$(date +%s)$$.labx"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-support-desk-lab" and d.get("tenants_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-support-desk-lab did not become ready on ${BASE_URL}" >&2
  exit 1
fi

# 相手の取り違えを防ぐ：この Compose プロジェクトのコンテナが、このチェックアウトから起動されたものか
app_cid="$(docker compose ps -q app)"
if [[ -z "$app_cid" ]]; then
  echo "ERROR: the app container of this compose project is not running (start it with: docker compose up -d --build)" >&2
  exit 1
fi
proj_name="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$app_cid")"
proj_dir="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$app_cid")"
if [[ "$(cd "$proj_dir" 2>/dev/null && pwd -P || true)" != "$(pwd -P)" ]]; then
  echo "ERROR: compose project '${proj_name}' was started from ${proj_dir}, not from this checkout ($(pwd -P))." >&2
  echo "       Give each checkout its own COMPOSE_PROJECT_NAME, LAB_PORT and LAB_DIRECT_PORT, and use them for up, this script and down." >&2
  exit 1
fi
echo "compose project: ${proj_name} (${proj_dir})"

# 無害な試験用ファイル（1x1 の PNG と、画像ではないただの文字列）をその場で作る
python3 - "$TMP_DIR" <<'PY'
import pathlib, struct, sys, zlib

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

d = pathlib.Path(sys.argv[1])
png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(b"\x00\xff\xff\xff"))
       + chunk(b"IEND", b""))
(d / "photo.png").write_bytes(png)
(d / "plain.txt").write_bytes(b"LAB-NOT-AN-IMAGE harmless text fixture\n")
PY

audit_count() {
  docker compose exec -T db psql -U postgres -d support_desk -t -A -c "SELECT count(*) FROM upload_audit_logs;"
}

# upload <出力ファイル> <送るファイル> <送信ファイル名> [save_as]  → HTTP ステータスを表示
upload() {
  local out="$1" src="$2" fname="$3" save_as="${4:-}"
  local args=(-s -o "$out" -w '%{http_code}' -m 10 -H "$AUTH_A" -F "file=@${src};filename=${fname}")
  if [[ -n "$save_as" ]]; then
    args+=(--form-string "save_as=${save_as}")
  fi
  curl "${args[@]}" "${BASE_URL}/api/uploads"
}

pre_logs="$(audit_count)"
if ! [[ "$pre_logs" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read upload_audit_logs count (got '${pre_logs}')" >&2
  exit 1
fi

echo "=== [1] Layer 1: the format check exists, but one specific operation slips past it ==="
code="$(upload "$TMP_DIR/r_ok.json" "$TMP_DIR/photo.png" "photo.png")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: normal PNG upload expected 200, got ${code}" >&2
  exit 1
fi
code="$(upload "$TMP_DIR/r_direct.json" "$TMP_DIR/plain.txt" "note.labx")"
if [[ "$code" != "415" ]]; then
  echo "FAIL: direct upload of a disallowed type expected 415 (the format check exists), got ${code}" >&2
  exit 1
fi
code="$(upload "$TMP_DIR/r_bypass.json" "$TMP_DIR/photo.png" "photo.png" "$PROBE_SAVE_AS")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: upload with the extra save_as field expected 200 on vulnerable main, got ${code}" >&2
  exit 1
fi
code="$(upload "$TMP_DIR/r_fake.json" "$TMP_DIR/plain.txt" "fake.png")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: non-image content named .png expected 200 on vulnerable main, got ${code}" >&2
  exit 1
fi

python3 - "$TMP_DIR/r_ok.json" "$TMP_DIR/r_direct.json" "$TMP_DIR/r_bypass.json" "$TMP_DIR/r_fake.json" "$PROBE_SAVE_AS" <<'PY'
import json, pathlib, sys
ok, direct, bypass, fake = (json.loads(pathlib.Path(p).read_text(encoding="utf-8")) for p in sys.argv[1:5])
probe = sys.argv[5]
if ok.get("status") != "stored" or ok.get("name") != "photo.png":
    sys.exit(f"FAIL: unexpected normal upload response {ok}")
if direct != {"detail": "file_type_not_allowed"}:
    sys.exit(f"FAIL: unexpected rejection body {direct}")
if bypass.get("status") != "stored" or bypass.get("name") != probe:
    sys.exit(f"FAIL: expected the file to be stored as {probe}, got {bypass}")
if fake.get("status") != "stored" or fake.get("name") != "fake.png":
    sys.exit(f"FAIL: expected fake.png to be stored, got {fake}")
print("REPRODUCED Layer 1: 'note.labx' is rejected (415), but the same kind of name is stored when sent through the unchecked save_as field; file content is not compared with the extension.")
PY

echo "=== [2] Layer 2: the stored file sits in the served area and is handled server-side ==="
code="$(curl -s -o "$TMP_DIR/marker.txt" -w '%{http_code}' -m 5 "${BASE_URL}/files/${PROBE_SAVE_AS}")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: GET /files/${PROBE_SAVE_AS} expected 200, got ${code}" >&2
  exit 1
fi
python3 - "$TMP_DIR/marker.txt" "$TMP_DIR/photo.png" <<'PY'
import hashlib, pathlib, sys
body = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
src = pathlib.Path(sys.argv[2]).read_bytes()
want = [
    "LAB-EXEC-MARKER server-side-processed",
    f"size={len(src)}",
    f"sha256={hashlib.sha256(src).hexdigest()}",
    "run_uid=0",
    "settings_file_readable=yes",
    "settings_keys=database.url,storage.master_key",
]
for w in want:
    if w not in body:
        sys.exit(f"FAIL: marker response is missing '{w}': {body!r}")
print("REPRODUCED Layer 2: the uploaded file was handled server-side as root (harmless fixed marker), from a place where the settings file is readable.")
PY

echo "=== [3] Layer 3: direct backend port, plaintext settings in the app tree, and an all-powerful DB role ==="
direct_resp="$(curl -fsS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" || true)"
if ! echo "$direct_resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-support-desk-lab" else 1)' 2>/dev/null; then
  echo "FAIL: expected direct backend port ${DIRECT_PORT} to serve jusnity-support-desk-lab" >&2
  exit 1
fi

# 値は表示しない。設定ファイルにキーがあるかと、そのロールで読める件数だけを数える。
docker compose exec -T app python3 - > "$TMP_DIR/db_probe.json" <<'PY'
import configparser, json, psycopg
cfg = configparser.ConfigParser()
cfg.read("/app/conf/desk_settings.ini", encoding="utf-8")
out = {"has_db_url": cfg.has_option("database", "url"), "has_storage_key": cfg.has_option("storage", "master_key")}
with psycopg.connect(cfg["database"]["url"], autocommit=True) as conn:
    out["is_super"] = conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0]
    out["inquiry_rows"], out["inquiry_tenants"] = conn.execute(
        "SELECT count(*), count(DISTINCT tenant_id) FROM visitor_inquiries").fetchone()
    out["archive_rows"] = conn.execute("SELECT count(*) FROM archive_objects").fetchone()[0]
    out["secret_rows"] = conn.execute("SELECT count(*) FROM integration_secrets").fetchone()[0]
print(json.dumps(out))
PY

python3 - "$TMP_DIR/db_probe.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
expected = {"has_db_url": True, "has_storage_key": True, "is_super": True,
            "inquiry_rows": 5, "inquiry_tenants": 3, "archive_rows": 3, "secret_rows": 2}
if d != expected:
    sys.exit(f"FAIL: expected {expected} on vulnerable main, got {d}")
print("REPRODUCED Layer 3: the settings file in the app tree holds the DB URL and the storage key, and that DB role is SUPERUSER "
      f"(reads {d['inquiry_rows']} inquiries of {d['inquiry_tenants']} tenants, {d['archive_rows']} archive entries, {d['secret_rows']} secrets).")
PY

echo "=== [4] Layer 4: nothing was recorded ==="
post_logs="$(audit_count)"
if [[ "$post_logs" != "$pre_logs" ]]; then
  echo "FAIL: expected 0 new audit rows on vulnerable main (pre=${pre_logs}, post=${post_logs})" >&2
  exit 1
fi
echo "REPRODUCED Layer 4: 4 upload attempts and 1 server-side handling left 0 new rows in upload_audit_logs."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
