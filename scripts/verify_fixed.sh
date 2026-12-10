#!/usr/bin/env bash
# 修正版 solution の4つの層を、手元の 127.0.0.1 と Docker の実機で1つずつ確かめるスクリプト。
# 第三者が管理するシステムには決して実行しないでください。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18580}"
DIRECT_PORT="${LAB_DIRECT_PORT:-18581}"
BASE_URL="http://127.0.0.1:${PORT}"
# 教材用の固定デモ担当者（db/init.sql の架空アカウント）
AUTH_A="Authorization: Bearer tok_operator_alpha"
AUTH_B="Authorization: Bearer tok_operator_bravo"
AUTH_BAD="Authorization: Bearer invalid_token_xyz"
UPLOAD_DIR_IN_APP="/var/lab-uploads"
# 検査に使う目印の名前は実行のたびに変える（前回の残りを合格に数えないため）
RUN_ID="$(date +%s)$$"
PROBE_SAVE_AS="lab_probe_${RUN_ID}.labx"
PROBE_DIRECT="lab_direct_probe_${RUN_ID}.labx"
PROBE_NOEXEC="lab_noexec_probe_${RUN_ID}.sh"
# 保存名の形（32桁の16進＋拡張子）をしているが、台帳には無い名前
PROBE_LEDGERLESS="$(python3 -c 'import uuid; print(uuid.uuid4().hex)').png"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
  docker compose exec -T app rm -f "${UPLOAD_DIR_IN_APP}/${PROBE_DIRECT}" "${UPLOAD_DIR_IN_APP}/${PROBE_NOEXEC}" "${UPLOAD_DIR_IN_APP}/${PROBE_LEDGERLESS}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-support-desk-lab" and d.get("variant")=="hardened-solution" and d.get("tenants_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-support-desk-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

db_sql() {
  docker compose exec -T db psql -U postgres -d support_desk -t -A -c "$1"
}
need_number() {
  if ! [[ "$2" =~ ^[0-9]+$ ]]; then
    echo "FAIL: could not read $1 (got '$2')" >&2
    exit 1
  fi
}
stored_file_count() {
  docker compose exec -T app sh -c "ls -A ${UPLOAD_DIR_IN_APP} | wc -l" | tr -d ' \r\n'
}

start_max_id="$(db_sql "SELECT coalesce(max(log_id), 0) FROM upload_audit_logs;")"
need_number "audit start id" "$start_max_id"
records_before="$(db_sql "SELECT count(*) FROM upload_records;")"
need_number "upload_records count" "$records_before"
files_before="$(stored_file_count)"
need_number "stored file count" "$files_before"

# 無害な試験用ファイルをその場で作る（1x1 の PNG、最小の PDF、ただの文字列、1.5MiB の PNG、空）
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
(d / "manual.pdf").write_bytes(b"%PDF-1.4\n% lab fixture (fictional, harmless)\n%%EOF\n")
(d / "plain.txt").write_bytes(b"LAB-NOT-AN-IMAGE harmless text fixture\n")
(d / "big.png").write_bytes(png + b"\x00" * (1024 * 1024 + 512 * 1024))
(d / "empty.png").write_bytes(b"")
PY

# upload <出力> <認証ヘッダー（空なら付けない）> <送るファイル> <送信ファイル名> [save_as] → HTTP ステータスを表示
upload() {
  local out="$1" auth="$2" src="$3" fname="$4" save_as="${5:-}"
  local args=(-s -o "$out" -w '%{http_code}' -m 15 -F "file=@${src};filename=${fname}")
  if [[ -n "$auth" ]]; then
    args+=(-H "$auth")
  fi
  if [[ -n "$save_as" ]]; then
    args+=(--form-string "save_as=${save_as}")
  fi
  curl "${args[@]}" "${BASE_URL}/api/uploads"
}

# expect_refused <説明> <期待ステータス> <期待 detail> <認証> <送るファイル> <送信ファイル名> [save_as]
expect_refused() {
  local label="$1" want_code="$2" want_detail="$3"
  shift 3
  local code
  code="$(upload "$TMP_DIR/refused.json" "$@")"
  if [[ "$code" != "$want_code" ]]; then
    echo "FAIL: ${label}: expected HTTP ${want_code}, got ${code}" >&2
    exit 1
  fi
  python3 - "$TMP_DIR/refused.json" "$want_detail" "$label" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: {sys.argv[3]}: unexpected body {d}")
PY
}

echo "=== [1] Layer 1: allowed files are accepted; every way around the format check is refused ==="
code="$(upload "$TMP_DIR/ok_png.json" "$AUTH_A" "$TMP_DIR/photo.png" "photo.png")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: normal PNG upload expected 200, got ${code}" >&2
  exit 1
fi
code="$(upload "$TMP_DIR/ok_pdf.json" "$AUTH_B" "$TMP_DIR/manual.pdf" "manual.pdf")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: normal PDF upload expected 200, got ${code}" >&2
  exit 1
fi

expect_refused "disallowed extension"            415 file_type_not_allowed   "$AUTH_A" "$TMP_DIR/plain.txt" "note.labx"
expect_refused "double extension"                415 file_type_not_allowed   "$AUTH_A" "$TMP_DIR/photo.png" "photo.png.labx"
expect_refused "upper-case extension"            415 file_type_not_allowed   "$AUTH_A" "$TMP_DIR/plain.txt" "NOTE.LABX"
expect_refused "extra save_as field"             422 unexpected_form_field   "$AUTH_A" "$TMP_DIR/photo.png" "photo.png" "$PROBE_SAVE_AS"
expect_refused "text content named .png"         415 content_mismatch        "$AUTH_A" "$TMP_DIR/plain.txt" "fake.png"
expect_refused "PNG content named .pdf"          415 content_mismatch        "$AUTH_A" "$TMP_DIR/photo.png" "swap.pdf"
expect_refused "file over 1MiB"                  413 file_too_large          "$AUTH_A" "$TMP_DIR/big.png"   "big.png"
expect_refused "empty file"                      422 empty_file              "$AUTH_A" "$TMP_DIR/empty.png" "empty.png"
expect_refused "no token"                        401 authentication_required ""        "$TMP_DIR/photo.png" "photo.png"
expect_refused "invalid token"                   401 authentication_required "$AUTH_BAD" "$TMP_DIR/photo.png" "photo.png"

curl -fsS -m 5 -H "$AUTH_A" "${BASE_URL}/api/uploads" > "$TMP_DIR/list_a.json"
curl -fsS -m 5 -H "$AUTH_B" "${BASE_URL}/api/uploads" > "$TMP_DIR/list_b.json"

python3 - "$TMP_DIR" <<'PY'
import json, pathlib, re, sys
d = pathlib.Path(sys.argv[1])
ok_png = json.loads((d / "ok_png.json").read_text(encoding="utf-8"))
ok_pdf = json.loads((d / "ok_pdf.json").read_text(encoding="utf-8"))
png_size = (d / "photo.png").stat().st_size
pdf_size = (d / "manual.pdf").stat().st_size

for label, got, ext, media, size in (("png", ok_png, "png", "image/png", png_size), ("pdf", ok_pdf, "pdf", "application/pdf", pdf_size)):
    if set(got.keys()) != {"status", "name", "url", "media_type", "size_bytes"}:
        sys.exit(f"FAIL: {label}: unexpected response keys {sorted(got.keys())}")
    name = got["name"]
    if got["status"] != "stored" or not re.fullmatch(r"[0-9a-f]{32}\." + ext, name):
        sys.exit(f"FAIL: {label}: stored name is not server-generated: {got}")
    if got["url"] != f"/files/{name}" or got["media_type"] != media or got["size_bytes"] != size:
        sys.exit(f"FAIL: {label}: unexpected response {got}")
    (d / f"{label}_name").write_text(name, encoding="utf-8")

names_a = [x["name"] for x in json.loads((d / "list_a.json").read_text(encoding="utf-8"))["items"]]
names_b = [x["name"] for x in json.loads((d / "list_b.json").read_text(encoding="utf-8"))["items"]]
if ok_png["name"] not in names_a or ok_pdf["name"] in names_a:
    sys.exit(f"FAIL: tenant A list is wrong: {names_a}")
if ok_pdf["name"] not in names_b or ok_png["name"] in names_b:
    sys.exit(f"FAIL: tenant B list is wrong: {names_b}")
for n in names_a + names_b:
    if not re.fullmatch(r"[0-9a-f]{32}\.(png|jpg|gif|pdf)", n):
        sys.exit(f"FAIL: a stored name is not server-generated: {n}")
PY
PNG_NAME="$(cat "$TMP_DIR/png_name")"
PDF_NAME="$(cat "$TMP_DIR/pdf_name")"

records_after="$(db_sql "SELECT count(*) FROM upload_records;")"
need_number "upload_records count" "$records_after"
files_after="$(stored_file_count)"
need_number "stored file count" "$files_after"
if [[ $((records_after - records_before)) -ne 2 || $((files_after - files_before)) -ne 2 ]]; then
  echo "FAIL: 12 upload requests should leave exactly 2 records and 2 files (records +$((records_after - records_before)), files +$((files_after - files_before)))" >&2
  exit 1
fi
echo "PASS [1]: PNG and PDF accepted; 8 invalid uploads and 2 unauthenticated uploads refused with exact status and body; only 2 records and 2 files were added."

echo "=== [2] Layer 2: server-generated names outside /app, authenticated same-tenant fixed-type delivery, no server-side handling, noexec, read-only root ==="
docker compose exec -T app python3 - "$PNG_NAME" "$PDF_NAME" "$PROBE_SAVE_AS" <<'PY'
import os, pathlib, sys
png_name, pdf_name, probe_save_as = sys.argv[1:4]
up = pathlib.Path("/var/lab-uploads")
for n in (png_name, pdf_name):
    if not (up / n).is_file():
        sys.exit(f"FAIL: stored file {n} is not in {up}")
client_names = {"photo.png", "manual.pdf", "note.labx", "photo.png.labx", "NOTE.LABX", probe_save_as, "fake.png", "swap.pdf", "big.png", "empty.png"}
for root in ("/app", "/var/lab-uploads", "/tmp"):
    for base, _dirs, files in os.walk(root):
        for f in files:
            if f in client_names or (f in (png_name, pdf_name) and root != "/var/lab-uploads"):
                sys.exit(f"FAIL: unexpected file {os.path.join(base, f)}")
mounts = {}
for line in open("/proc/mounts", encoding="utf-8"):
    parts = line.split()
    mounts[parts[1]] = (parts[2], set(parts[3].split(",")))
for mp in ("/var/lab-uploads", "/tmp"):
    if mp not in mounts or mounts[mp][0] != "tmpfs":
        sys.exit(f"FAIL: {mp} is not a separate tmpfs mount")
    for want in ("noexec", "nosuid", "nodev"):
        if want not in mounts[mp][1]:
            sys.exit(f"FAIL: {mp} mount is missing {want}: {sorted(mounts[mp][1])}")
PY

# 配信は、アップロードした担当者（PNG は担当者A、PDF は担当者B）のトークンで取りに行く
for spec in "png:${PNG_NAME}:image/png:photo.png" "pdf:${PDF_NAME}:application/pdf:manual.pdf"; do
  IFS=: read -r label name media src <<<"$spec"
  if [[ "$label" == "png" ]]; then
    dl_auth="$AUTH_A"
  else
    dl_auth="$AUTH_B"
  fi
  code="$(curl -s -D "$TMP_DIR/dl_${label}.hdr" -o "$TMP_DIR/dl_${label}.bin" -w '%{http_code}' -m 5 -H "$dl_auth" "${BASE_URL}/files/${name}")"
  if [[ "$code" != "200" ]]; then
    echo "FAIL: download of ${name} expected 200, got ${code}" >&2
    exit 1
  fi
  python3 - "$TMP_DIR/dl_${label}.hdr" "$TMP_DIR/dl_${label}.bin" "$TMP_DIR/${src}" "$media" "$name" <<'PY'
import hashlib, pathlib, sys
hdr_path, got_path, src_path, media, name = sys.argv[1:6]
headers = {}
for line in pathlib.Path(hdr_path).read_text(encoding="utf-8", errors="replace").splitlines()[1:]:
    if ":" in line:
        k, v = line.split(":", 1)
        headers[k.strip().lower()] = v.strip()
if hashlib.sha256(pathlib.Path(got_path).read_bytes()).hexdigest() != hashlib.sha256(pathlib.Path(src_path).read_bytes()).hexdigest():
    sys.exit(f"FAIL: downloaded bytes of {name} differ from the uploaded file")
if headers.get("content-type") != media:
    sys.exit(f"FAIL: {name}: content-type is {headers.get('content-type')!r}, expected {media!r}")
if headers.get("x-content-type-options") != "nosniff":
    sys.exit(f"FAIL: {name}: X-Content-Type-Options: nosniff is missing")
if headers.get("content-disposition") != f'attachment; filename="{name}"':
    sys.exit(f"FAIL: {name}: unexpected Content-Disposition {headers.get('content-disposition')!r}")
PY
done

# expect_download_refused <説明> <期待ステータス> <期待 detail> <認証ヘッダー（空なら付けない）> <名前>
# ステータスと本文が決まった形で、ファイルの中身も目印も返っていないことを確かめる。
expect_download_refused() {
  local label="$1" want_code="$2" want_detail="$3" auth="$4" name="$5"
  local args=(-s -o "$TMP_DIR/dl_refused.bin" -w '%{http_code}' -m 5)
  if [[ -n "$auth" ]]; then
    args+=(-H "$auth")
  fi
  local code
  code="$(curl "${args[@]}" "${BASE_URL}/files/${name}")"
  if [[ "$code" != "$want_code" ]]; then
    echo "FAIL: ${label}: GET /files/${name} expected HTTP ${want_code}, got ${code}" >&2
    exit 1
  fi
  python3 - "$TMP_DIR/dl_refused.bin" "$want_detail" "$label" <<'PY'
import json, pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_bytes()
for leak in (b"LAB-EXEC-MARKER", b"LAB-DIRECT-PROBE", b"\x89PNG", b"%PDF"):
    if leak in raw:
        sys.exit(f"FAIL: {sys.argv[3]}: the response was handled or served: {raw[:80]!r}")
try:
    body = json.loads(raw.decode("utf-8"))
except Exception:
    sys.exit(f"FAIL: {sys.argv[3]}: unexpected body {raw[:80]!r}")
if body != {"detail": sys.argv[2]}:
    sys.exit(f"FAIL: {sys.argv[3]}: unexpected body {body}")
PY
}

# 配信の認証と利用企業の照合：保存名を知っていても、トークンなし・無効なトークンでは取れない。
# ほかの利用企業の担当者には、無いものと同じ応答（404）を返す。
expect_download_refused "download without token"           401 authentication_required ""          "$PNG_NAME"
expect_download_refused "download with invalid token"      401 authentication_required "$AUTH_BAD" "$PNG_NAME"
expect_download_refused "download by another tenant"       404 not_found               "$AUTH_A"   "$PDF_NAME"

# 保存先に直接置いたファイルは、.labx でも、保存名の形をした台帳に無い名前でも、認証済みの担当者に
# 配られず、サーバー側の処理にも回らないこと（L1 とは独立に確かめる）
if ! docker compose exec -T app sh -c "printf 'LAB-DIRECT-PROBE\n' > ${UPLOAD_DIR_IN_APP}/${PROBE_DIRECT} && test -f ${UPLOAD_DIR_IN_APP}/${PROBE_DIRECT} && printf 'LAB-DIRECT-PROBE\n' > ${UPLOAD_DIR_IN_APP}/${PROBE_LEDGERLESS} && test -f ${UPLOAD_DIR_IN_APP}/${PROBE_LEDGERLESS}"; then
  echo "FAIL: could not place the direct probe files in ${UPLOAD_DIR_IN_APP}" >&2
  exit 1
fi
expect_download_refused "directly placed .labx"            404 not_found               "$AUTH_A"   "$PROBE_DIRECT"
expect_download_refused "name sent through save_as"        404 not_found               "$AUTH_A"   "$PROBE_SAVE_AS"
expect_download_refused "stored-name shape, not in ledger" 404 not_found               "$AUTH_A"   "$PROBE_LEDGERLESS"
docker compose exec -T app rm -f "${UPLOAD_DIR_IN_APP}/${PROBE_DIRECT}" "${UPLOAD_DIR_IN_APP}/${PROBE_LEDGERLESS}"

# noexec の実測：保存先に書けて実行ビットも付けられるが、実行だけが拒否される（終了コード 126）
noexec_rc=0
noexec_out="$(docker compose exec -T app sh -c "
  p=${UPLOAD_DIR_IN_APP}/${PROBE_NOEXEC}
  printf '#!/bin/sh\necho LAB-NOEXEC-PROBE-RAN\n' > \"\$p\" || exit 90
  chmod 700 \"\$p\" || exit 91
  [ \"\$(stat -c %a \"\$p\")\" = 700 ] || exit 92
  \"\$p\"; rc=\$?
  rm -f \"\$p\"
  exit \$rc
" 2>&1)" || noexec_rc=$?
if [[ "$noexec_rc" -ne 126 ]] || [[ "$noexec_out" == *"LAB-NOEXEC-PROBE-RAN"* ]]; then
  echo "FAIL: executing a file in ${UPLOAD_DIR_IN_APP} should be refused with exit code 126 (rc=${noexec_rc}, output=${noexec_out})" >&2
  exit 1
fi

# 読み取り専用ルートの実測：root でも /app に書けない
app_cid="$(docker compose ps -q app)"
if [[ -z "$app_cid" ]]; then
  echo "FAIL: app container not found" >&2
  exit 1
fi
if [[ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$app_cid")" != "true" ]]; then
  echo "FAIL: app root filesystem is not read-only" >&2
  exit 1
fi
ro_out="$(docker compose exec -T -u 0 app sh -c 'if touch /app/lab_write_probe 2>/dev/null; then rm -f /app/lab_write_probe; echo WRITABLE; else echo READONLY_OK; fi')"
if [[ "$ro_out" != "READONLY_OK" ]]; then
  echo "FAIL: /app is writable inside the app container (got '${ro_out}')" >&2
  exit 1
fi
echo "PASS [2]: files stored only in ${UPLOAD_DIR_IN_APP} under server-generated names, served only to an authenticated operator of the same tenant with fixed type + nosniff + attachment, unlisted files and .labx never served or handled, exec refused (126), root filesystem read-only."

echo "=== [3] Layer 3: host ports, non-root process, no settings file or storage key in the app, least-privilege DB role, network separation ==="
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: db or gateway container not found" >&2
  exit 1
fi

python3 - "$app_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys

app_cid, db_cid, gw_cid, port = sys.argv[1:5]

def inspect(kind, ident, fmt):
    return json.loads(subprocess.check_output(["docker", kind, "inspect", "-f", fmt, ident], text=True))

def ports(cid):
    return inspect("container", cid, "{{json .NetworkSettings.Ports}}")

def networks(cid):
    return inspect("container", cid, "{{json .NetworkSettings.Networks}}")

if any(v for v in ports(app_cid).values()):
    sys.exit(f"FAIL: app has published host ports: {ports(app_cid)}")
if any(v for v in ports(db_cid).values()):
    sys.exit(f"FAIL: db has published host ports: {ports(db_cid)}")
gw_ports = ports(gw_cid)
gw_8080 = gw_ports.get("8080/tcp") or []
others = {k: v for k, v in gw_ports.items() if k != "8080/tcp" and v}
if others or len(gw_8080) != 1 or gw_8080[0].get("HostIp") != "127.0.0.1" or gw_8080[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway port binding is not strictly 127.0.0.1:{port}: {gw_ports}")

app_nets, db_nets, gw_nets = (sorted(networks(c).keys()) for c in (app_cid, db_cid, gw_cid))
if len(db_nets) != 1 or not db_nets[0].endswith("_backend"):
    sys.exit(f"FAIL: db must be attached to the backend network only: {db_nets}")
if len(gw_nets) != 1 or not gw_nets[0].endswith("_frontend"):
    sys.exit(f"FAIL: gateway must be attached to the frontend network only: {gw_nets}")
if app_nets != sorted([db_nets[0], gw_nets[0]]):
    sys.exit(f"FAIL: app must be attached to exactly frontend and backend: {app_nets}")
if inspect("network", db_nets[0], "{{json .Internal}}") is not True:
    sys.exit("FAIL: backend network is not internal")
if inspect("network", gw_nets[0], "{{json .Internal}}") is not False:
    sys.exit("FAIL: frontend network is unexpectedly internal")
PY

direct_rc=0
curl -s -o /dev/null -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" || direct_rc=$?
if [[ "$direct_rc" -ne 7 ]]; then
  echo "FAIL: direct backend port ${DIRECT_PORT} should refuse connections (curl exit 7), got exit ${direct_rc}" >&2
  exit 1
fi

# 到達性の実測：gateway から app には届き（対照）、db には届かない。db から gateway にも届かない。
if ! docker compose exec -T gateway nc -z -w 2 app 8000; then
  echo "FAIL: control check failed: gateway cannot reach app:8000" >&2
  exit 1
fi
if docker compose exec -T gateway nc -z -w 2 db 5432 >/dev/null 2>&1; then
  echo "FAIL: gateway can reach db:5432 (network separation is broken)" >&2
  exit 1
fi
if ! docker compose exec -T db nc -z -w 2 app 8000; then
  echo "FAIL: control check failed: db cannot reach app:8000 on the backend network" >&2
  exit 1
fi
if docker compose exec -T db nc -z -w 2 gateway 8080 >/dev/null 2>&1; then
  echo "FAIL: db can reach gateway:8080 (db is not confined to the backend network)" >&2
  exit 1
fi

token_rows="$(db_sql "SELECT count(*) FILTER (WHERE token_sha256 ~ '^[0-9a-f]{64}$') || '/' || count(*) FROM operator_accounts;")"
if [[ "$token_rows" != "2/2" ]]; then
  echo "FAIL: operator tokens must be stored as SHA-256 hex (got ${token_rows})" >&2
  exit 1
fi

pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status") if l.startswith("Uid:")][0])' | tr -d ' \r\n')"
if [[ "$pid1_uid" != "10001" ]]; then
  echo "FAIL: app PID 1 should run as uid 10001, got '${pid1_uid}'" >&2
  exit 1
fi

docker compose exec -T app python3 - <<'PY'
import os, sys, psycopg

# 設定ファイルとストレージの鍵が、アプリのコンテナに無いこと
if os.path.exists("/app/conf"):
    sys.exit("FAIL: /app/conf still exists in the app container")
needle = b"master_key"
for base, _dirs, files in os.walk("/app"):
    for f in files:
        p = os.path.join(base, f)
        with open(p, "rb") as fh:
            if needle in fh.read().lower():
                sys.exit(f"FAIL: storage key material is referenced in {p}")
for k, v in os.environ.items():
    if "master_key" in k.lower() or "master_key" in v.lower() or "desk_owner" in v:
        sys.exit(f"FAIL: environment variable {k} carries storage key or owner-role material")

denied = [
    ("inquiry_name", "SELECT visitor_name FROM visitor_inquiries LIMIT 1"),
    ("inquiry_count", "SELECT count(*) FROM visitor_inquiries"),
    ("archive_key", "SELECT object_key FROM archive_objects LIMIT 1"),
    ("secret_value", "SELECT secret_value FROM integration_secrets LIMIT 1"),
    ("company_name", "SELECT company_name FROM tenant_companies LIMIT 1"),
    ("operator_name", "SELECT display_name FROM operator_accounts LIMIT 1"),
    ("update_record", "UPDATE upload_records SET media_type = 'image/png'"),
    ("delete_record", "DELETE FROM upload_records"),
    ("delete_operator", "DELETE FROM operator_accounts"),
    ("audit_select", "SELECT * FROM upload_audit_logs LIMIT 1"),
    ("audit_update", "UPDATE upload_audit_logs SET decision = 'allowed'"),
    ("audit_delete", "DELETE FROM upload_audit_logs"),
    ("server_file_read", "SELECT pg_read_file('/etc/hostname')"),
    ("create_table", "CREATE TABLE lab_probe_tbl (x integer)"),
]

with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    who, is_super = conn.execute("SELECT current_user, usesuper FROM pg_user WHERE usename = current_user").fetchone()
    if who != "desk_upload_app" or is_super is not False:
        sys.exit(f"FAIL: app DB role is {who} (superuser={is_super})")
    # 対照：仕事に要る読み取りはできる
    if conn.execute("SELECT count(*) FROM tenant_companies").fetchone()[0] != 3:
        sys.exit("FAIL: control query on tenant_companies did not return 3")
    for label, sql in denied:
        try:
            with conn.cursor() as cur:
                cur.execute("BEGIN")
                cur.execute(sql)
                cur.execute("ROLLBACK")
            sys.exit(f"FAIL: {label} unexpectedly succeeded")
        except psycopg.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except Exception:
                pass
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")

# main にあった管理ロールの接続情報では入れないこと
try:
    psycopg.connect("postgresql://desk_owner:desk_owner_demo_pass@db:5432/support_desk", connect_timeout=5).close()
    sys.exit("FAIL: the old owner-role credentials still work")
except psycopg.OperationalError as exc:
    msg = str(exc)
    if "password authentication failed" not in msg and "does not exist" not in msg:
        sys.exit(f"FAIL: old credentials failed for an unexpected reason: {msg}")
print(f"PASS [3] (db): role desk_upload_app is not superuser, {len(denied)} out-of-scope operations denied with 42501, old owner credentials rejected.")
PY
echo "PASS [3]: only gateway is published on 127.0.0.1:${PORT}, direct port ${DIRECT_PORT} refused, db reachable only from app, PID 1 uid=10001, tokens stored as SHA-256, no settings file or storage key in the app."

echo "=== [4] Layer 4: every upload and download in this run is recorded 1-to-1, without content or tokens ==="
db_sql "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor_account_id, endpoint_kind, object_ref, decision, reason_code, size_bytes FROM upload_audit_logs WHERE log_id > ${start_max_id} ORDER BY log_id) t;" > "$TMP_DIR/new_audits.json"

python3 - "$TMP_DIR" "$PNG_NAME" "$PDF_NAME" "$PROBE_DIRECT" "$PROBE_SAVE_AS" "$PROBE_LEDGERLESS" <<'PY'
import json, pathlib, sys

d = pathlib.Path(sys.argv[1])
png_name, pdf_name, probe_direct, probe_save_as, probe_ledgerless = sys.argv[2:7]
size = {n: (d / n).stat().st_size for n in ("photo.png", "manual.pdf", "plain.txt", "big.png")}
raw = (d / "new_audits.json").read_text(encoding="utf-8")
rows = json.loads(raw)

expected = [
    (1, "upload", png_name, "allowed", "stored", size["photo.png"]),
    (2, "upload", pdf_name, "allowed", "stored", size["manual.pdf"]),
    (1, "upload", "note.labx", "denied_validation", "file_type_not_allowed", size["plain.txt"]),
    (1, "upload", "photo.png.labx", "denied_validation", "file_type_not_allowed", size["photo.png"]),
    (1, "upload", "NOTE.LABX", "denied_validation", "file_type_not_allowed", size["plain.txt"]),
    (1, "upload", "photo.png", "denied_validation", "unexpected_form_field", 0),
    (1, "upload", "fake.png", "denied_validation", "content_mismatch", size["plain.txt"]),
    (1, "upload", "swap.pdf", "denied_validation", "content_mismatch", size["photo.png"]),
    (1, "upload", "big.png", "denied_validation", "file_too_large", size["big.png"]),
    (1, "upload", "empty.png", "denied_validation", "empty_file", 0),
    (None, "upload", "-", "denied_unauthenticated", "authentication_required", 0),
    (None, "upload", "-", "denied_unauthenticated", "authentication_required", 0),
    (1, "download", png_name, "allowed", "served", size["photo.png"]),
    (2, "download", pdf_name, "allowed", "served", size["manual.pdf"]),
    (None, "download", png_name, "denied_unauthenticated", "authentication_required", 0),
    (None, "download", png_name, "denied_unauthenticated", "authentication_required", 0),
    (1, "download", pdf_name, "denied_tenant", "tenant_mismatch", 0),
    (1, "download", probe_direct, "not_found", "not_found", 0),
    (1, "download", probe_save_as, "not_found", "not_found", 0),
    (1, "download", probe_ledgerless, "not_found", "not_found", 0),
]
actual = [(r["actor_account_id"], r["endpoint_kind"], r["object_ref"], r["decision"], r["reason_code"], r["size_bytes"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch!\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")

for secret in ("tok_", "Bearer", "invalid_token", "LAB-NOT-AN-IMAGE", "LAB-DIRECT-PROBE", "%PDF", "IHDR"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive or content value '{secret}' leaked into upload_audit_logs")

print(f"PASS [4]: all {len(actual)} upload/download requests matched 1-to-1 in upload_audit_logs with no token or file content.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
