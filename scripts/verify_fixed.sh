#!/usr/bin/env bash
# 修正版 solution の4つの層を、手元の 127.0.0.1 と Docker の実機で1つずつ確かめるスクリプト。
# 第三者が管理するシステムには決して実行しないでください。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18580}"
DIRECT_PORT="${LAB_DIRECT_PORT:-18581}"
BASE_URL="http://127.0.0.1:${PORT}"
# 教材用の固定デモ担当者（db/init.sql の架空アカウント）
TOKEN_A="tok_operator_alpha"
AUTH_A="Authorization: Bearer ${TOKEN_A}"
AUTH_B="Authorization: Bearer tok_operator_bravo"
AUTH_BAD="Authorization: Bearer invalid_token_xyz"
UPLOAD_DIR_IN_APP="/var/lab-uploads"
# 検査に使う目印の名前は実行のたびに変える（前回の残りを合格に数えないため）
RUN_ID="$(date +%s)$$"
PROBE_SAVE_AS="lab_probe_${RUN_ID}.labx"
PROBE_DIRECT="lab_direct_probe_${RUN_ID}.labx"
PROBE_NOEXEC="lab_noexec_probe_${RUN_ID}.sh"
PROBE_RO="/app/.lab_ro_probe_${RUN_ID}"
# 保存名の形（32桁の16進＋拡張子）をしているが、台帳には無い名前
PROBE_LEDGERLESS="$(python3 -c 'import uuid; print(uuid.uuid4().hex)').png"
# 利用者がファイル名や URL にトークンを紛れ込ませた場合（記録に写らないことを確かめる）
TOKEN_NAME="${TOKEN_A}.labx"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
  # 消すのは、この実行が作った名前（RUN_ID・新しい UUID 入り）のファイルだけ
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
  echo "       Give each checkout its own COMPOSE_PROJECT_NAME and LAB_PORT, and use them for up, this script and down." >&2
  exit 1
fi
echo "compose project: ${proj_name} (${proj_dir})"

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
gateway_413_count() {
  # ゲートウェイが自分で断った（アプリに渡さなかった）行だけを数える（upstream=-）
  docker compose logs --no-color gateway 2>/dev/null | python3 -c 'import sys; print(sum(1 for l in sys.stdin if "\"POST /api/uploads HTTP/1.1\" 413 upstream=- " in l))'
}

# 台帳（DB）と保存先（一時領域）が食い違っていないこと。app だけを作り直すとファイルだけが消える。
db_sql "SELECT coalesce(string_agg(stored_name, E'\n' ORDER BY stored_name), '') FROM upload_records;" > "$TMP_DIR/ledger_names.txt"
docker compose exec -T app sh -c "ls -A ${UPLOAD_DIR_IN_APP}" > "$TMP_DIR/store_names.txt"
python3 - "$TMP_DIR/ledger_names.txt" "$TMP_DIR/store_names.txt" <<'PY'
import pathlib, sys
ledger = {l.strip() for l in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines() if l.strip()}
store = {l.strip() for l in pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines() if l.strip()}
if ledger != store:
    sys.exit("FAIL: upload_records and the files in /var/lab-uploads do not match "
             f"(ledger only: {len(ledger - store)}, files only: {len(store - ledger)}). The upload area is a tmpfs that is lost "
             "when the app container is recreated; reset both with: docker compose down -v && docker compose up -d --build")
PY

start_max_id="$(db_sql "SELECT coalesce(max(log_id), 0) FROM upload_audit_logs;")"
need_number "audit start id" "$start_max_id"
records_before="$(db_sql "SELECT count(*) FROM upload_records;")"
need_number "upload_records count" "$records_before"
files_before="$(stored_file_count)"
need_number "stored file count" "$files_before"
gw413_before="$(gateway_413_count)"
need_number "gateway 413 count" "$gw413_before"

# 無害な試験用ファイルをその場で作る（1x1 の PNG、1ページの白紙の PDF、ただの文字列、
# ちょうど 1MiB と 1MiB+1 バイトの PNG、ゲートウェイの上限を超える 2.5MiB の PNG、空）
python3 - "$TMP_DIR" <<'PY'
import pathlib, struct, sys, zlib

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

def png(total=None):
    head = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(b"\x00\xff\xff\xff"))
    tail = chunk(b"IEND", b"")
    if total is None:
        return head + tail
    pad = total - len(head) - len(tail) - 12 - len(b"Comment\x00")
    return head + chunk(b"tEXt", b"Comment\x00" + b"a" * pad) + tail

def pdf():
    objs = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 72 72] >>"]
    out, offsets = b"%PDF-1.4\n", []
    for i, o in enumerate(objs, 1):
        offsets.append(len(out))
        out += f"{i} 0 obj\n".encode() + o + b"\nendobj\n"
    xref = len(out)
    out += f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode()
    out += b"".join(f"{off:010d} 00000 n \n".encode() for off in offsets)
    out += f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    return out

d = pathlib.Path(sys.argv[1])
(d / "photo.png").write_bytes(png())
(d / "manual.pdf").write_bytes(pdf())
(d / "plain.txt").write_bytes(b"LAB-NOT-AN-IMAGE harmless text fixture\n")
(d / "exact.png").write_bytes(png(1024 * 1024))
(d / "over.png").write_bytes(png(1024 * 1024 + 1))
(d / "huge.png").write_bytes(png(2 * 1024 * 1024 + 512 * 1024))
(d / "empty.png").write_bytes(b"")
for n, size in (("exact.png", 1048576), ("over.png", 1048577)):
    if (d / n).stat().st_size != size:
        sys.exit(f"FAIL: fixture {n} has the wrong size")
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
for spec in "ok_png|${AUTH_A}|photo.png|photo.png" "ok_pdf|${AUTH_B}|manual.pdf|manual.pdf" "ok_exact|${AUTH_A}|exact.png|exact.png"; do
  IFS='|' read -r label auth src fname <<<"$spec"
  code="$(upload "$TMP_DIR/${label}.json" "$auth" "$TMP_DIR/${src}" "$fname")"
  if [[ "$code" != "200" ]]; then
    echo "FAIL: ${label}: normal upload of ${fname} expected 200, got ${code}" >&2
    exit 1
  fi
done

expect_refused "disallowed extension"            415 file_type_not_allowed   "$AUTH_A" "$TMP_DIR/plain.txt" "note.labx"
expect_refused "double extension"                415 file_type_not_allowed   "$AUTH_A" "$TMP_DIR/photo.png" "photo.png.labx"
expect_refused "upper-case extension"            415 file_type_not_allowed   "$AUTH_A" "$TMP_DIR/plain.txt" "NOTE.LABX"
expect_refused "extra save_as field"             422 unexpected_form_field   "$AUTH_A" "$TMP_DIR/photo.png" "photo.png" "$PROBE_SAVE_AS"
expect_refused "text content named .png"         415 content_mismatch        "$AUTH_A" "$TMP_DIR/plain.txt" "fake.png"
expect_refused "PNG content named .pdf"          415 content_mismatch        "$AUTH_A" "$TMP_DIR/photo.png" "swap.pdf"
expect_refused "file of 1MiB + 1 byte"           413 file_too_large          "$AUTH_A" "$TMP_DIR/over.png"  "over.png"
expect_refused "empty file"                      422 empty_file              "$AUTH_A" "$TMP_DIR/empty.png" "empty.png"
expect_refused "token typed into the file name"  415 file_type_not_allowed   "$AUTH_A" "$TMP_DIR/plain.txt" "$TOKEN_NAME"
expect_refused "no token"                        401 authentication_required ""        "$TMP_DIR/photo.png" "photo.png"
expect_refused "invalid token"                   401 authentication_required "$AUTH_BAD" "$TMP_DIR/photo.png" "photo.png"

# ゲートウェイ（Nginx）の上限 2MiB を超える要求は、アプリに届く前に 413 で断られる。
# この要求は upload_audit_logs には残らず、ゲートウェイのアクセスログにだけ残る（README の範囲）。
code="$(upload "$TMP_DIR/gw_refused.html" "$AUTH_A" "$TMP_DIR/huge.png" "huge.png")"
if [[ "$code" != "413" ]] || ! grep -q "413 Request Entity Too Large" "$TMP_DIR/gw_refused.html"; then
  echo "FAIL: request over the gateway limit should be refused by Nginx with 413 (got ${code})" >&2
  exit 1
fi
gw413_after="$(gateway_413_count)"
need_number "gateway 413 count" "$gw413_after"
if [[ $((gw413_after - gw413_before)) -ne 1 ]]; then
  echo "FAIL: the gateway access log should hold exactly 1 new 'POST /api/uploads 413 upstream=-' line (got +$((gw413_after - gw413_before)))" >&2
  exit 1
fi

curl -fsS -m 5 -H "$AUTH_A" "${BASE_URL}/api/uploads" > "$TMP_DIR/list_a.json"
curl -fsS -m 5 -H "$AUTH_B" "${BASE_URL}/api/uploads" > "$TMP_DIR/list_b.json"

python3 - "$TMP_DIR" <<'PY'
import json, pathlib, re, sys
d = pathlib.Path(sys.argv[1])
checks = (("ok_png", "photo.png", "png", "image/png"), ("ok_pdf", "manual.pdf", "pdf", "application/pdf"),
          ("ok_exact", "exact.png", "png", "image/png"))
got = {}
for label, src, ext, media in checks:
    o = json.loads((d / f"{label}.json").read_text(encoding="utf-8"))
    size = (d / src).stat().st_size
    if set(o.keys()) != {"status", "name", "url", "media_type", "size_bytes"}:
        sys.exit(f"FAIL: {label}: unexpected response keys {sorted(o.keys())}")
    name = o["name"]
    if o["status"] != "stored" or not re.fullmatch(r"[0-9a-f]{32}\." + ext, name):
        sys.exit(f"FAIL: {label}: stored name is not server-generated: {o}")
    if o["url"] != f"/files/{name}" or o["media_type"] != media or o["size_bytes"] != size:
        sys.exit(f"FAIL: {label}: unexpected response {o}")
    (d / f"{label}_name").write_text(name, encoding="utf-8")
    got[label] = name

list_a = json.loads((d / "list_a.json").read_text(encoding="utf-8"))
list_b = json.loads((d / "list_b.json").read_text(encoding="utf-8"))
names_a = [x["name"] for x in list_a["items"]]
names_b = [x["name"] for x in list_b["items"]]
if list_a.get("missing_files") != 0 or list_b.get("missing_files") != 0:
    sys.exit(f"FAIL: the upload list reports ledger rows without files: {list_a.get('missing_files')}, {list_b.get('missing_files')}")
if got["ok_png"] not in names_a or got["ok_exact"] not in names_a or got["ok_pdf"] in names_a:
    sys.exit(f"FAIL: tenant A list is wrong: {names_a}")
if got["ok_pdf"] not in names_b or got["ok_png"] in names_b or got["ok_exact"] in names_b:
    sys.exit(f"FAIL: tenant B list is wrong: {names_b}")
for n in names_a + names_b:
    if not re.fullmatch(r"[0-9a-f]{32}\.(png|jpg|gif|pdf)", n):
        sys.exit(f"FAIL: a stored name is not server-generated: {n}")
PY
PNG_NAME="$(cat "$TMP_DIR/ok_png_name")"
PDF_NAME="$(cat "$TMP_DIR/ok_pdf_name")"
EXACT_NAME="$(cat "$TMP_DIR/ok_exact_name")"

records_after="$(db_sql "SELECT count(*) FROM upload_records;")"
need_number "upload_records count" "$records_after"
files_after="$(stored_file_count)"
need_number "stored file count" "$files_after"
if [[ $((records_after - records_before)) -ne 3 || $((files_after - files_before)) -ne 3 ]]; then
  echo "FAIL: 15 upload requests should leave exactly 3 records and 3 files (records +$((records_after - records_before)), files +$((files_after - files_before)))" >&2
  exit 1
fi
echo "PASS [1]: PNG, PDF and an exactly-1MiB PNG accepted; 9 invalid uploads and 2 unauthenticated uploads refused by the app with exact status and body; a request over the gateway limit refused by Nginx (413, logged by the gateway); only 3 records and 3 files were added."

echo "=== [2] Layer 2: server-generated names outside /app, authenticated same-tenant fixed-type delivery, no server-side handling, noexec, read-only root ==="
docker compose exec -T app python3 - "$PNG_NAME" "$PDF_NAME" "$EXACT_NAME" "$PROBE_SAVE_AS" "$TOKEN_NAME" <<'PY'
import os, pathlib, sys
png_name, pdf_name, exact_name, probe_save_as, token_name = sys.argv[1:6]
up = pathlib.Path("/var/lab-uploads")
for n in (png_name, pdf_name, exact_name):
    if not (up / n).is_file():
        sys.exit(f"FAIL: stored file {n} is not in {up}")
client_names = {"photo.png", "manual.pdf", "exact.png", "over.png", "huge.png", "note.labx", "photo.png.labx", "NOTE.LABX",
                probe_save_as, "fake.png", "swap.pdf", "empty.png", token_name}
for root in ("/app", "/var/lab-uploads", "/tmp"):
    for base, _dirs, files in os.walk(root):
        for f in files:
            if f in client_names or (f in (png_name, pdf_name, exact_name) and root != "/var/lab-uploads"):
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
# 配られず、サーバー側の処理にも回らないこと（L1 とは独立に確かめる）。
# 置くときは既にある同名のファイルを上書きしない（set -C）。
if ! docker compose exec -T app sh -c "set -C; printf 'LAB-DIRECT-PROBE\n' > ${UPLOAD_DIR_IN_APP}/${PROBE_DIRECT} && printf 'LAB-DIRECT-PROBE\n' > ${UPLOAD_DIR_IN_APP}/${PROBE_LEDGERLESS}"; then
  echo "FAIL: could not place the direct probe files in ${UPLOAD_DIR_IN_APP}" >&2
  exit 1
fi
expect_download_refused "directly placed .labx"            404 not_found               "$AUTH_A"   "$PROBE_DIRECT"
expect_download_refused "name sent through save_as"        404 not_found               "$AUTH_A"   "$PROBE_SAVE_AS"
expect_download_refused "stored-name shape, not in ledger" 404 not_found               "$AUTH_A"   "$PROBE_LEDGERLESS"
expect_download_refused "token typed into the URL"         401 authentication_required ""          "$TOKEN_A"
docker compose exec -T app rm -f "${UPLOAD_DIR_IN_APP}/${PROBE_DIRECT}" "${UPLOAD_DIR_IN_APP}/${PROBE_LEDGERLESS}"

# noexec の実測：保存先に書けて実行ビットも付けられるが、実行だけが拒否される（終了コード 126）
noexec_rc=0
noexec_out="$(docker compose exec -T app sh -c "
  p=${UPLOAD_DIR_IN_APP}/${PROBE_NOEXEC}
  set -C
  printf '#!/bin/sh\necho LAB-NOEXEC-PROBE-RAN\n' > \"\$p\" || exit 90
  set +C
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

# 読み取り専用ルートの実測：root でも /app に書けない（試す名前は実行のたびに変え、既にあれば触らない）
if [[ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$app_cid")" != "true" ]]; then
  echo "FAIL: app root filesystem is not read-only" >&2
  exit 1
fi
ro_out="$(docker compose exec -T -u 0 app sh -c "p='${PROBE_RO}'; if [ -e \"\$p\" ]; then echo EXISTS; elif (set -C; : > \"\$p\") 2>/dev/null; then rm -f \"\$p\"; echo WRITABLE; else echo READONLY_OK; fi")"
if [[ "$ro_out" != "READONLY_OK" ]]; then
  echo "FAIL: /app is writable inside the app container, or the probe name already exists (got '${ro_out}')" >&2
  exit 1
fi
echo "PASS [2]: files stored only in ${UPLOAD_DIR_IN_APP} under server-generated names, served only to an authenticated operator of the same tenant with fixed type + nosniff + attachment, unlisted files and .labx never served or handled, exec refused (126), root filesystem read-only."

echo "=== [3] Layer 3: host ports, non-root process, no settings file or storage key in the app, least-privilege DB role, admin login only inside db, network separation ==="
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

for label, cid in (("app", app_cid), ("db", db_cid)):
    if any(v for v in ports(cid).values()) or inspect("container", cid, "{{json .HostConfig.PortBindings}}"):
        sys.exit(f"FAIL: {label} has published host ports: {ports(cid)}")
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

# 直通ポート：主な判定は上の Docker の公開設定（app にホストポートが無い）。ここでは補助として、
# 直通ポートにこのラボが応答しないことを見る。別のプログラムがそのポートを使っているときは、
# このラボの穴ではないので、知らせるだけにする。
direct_rc=0
direct_body="$(curl -s -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null)" || direct_rc=$?
if [[ "$direct_rc" -ne 7 ]]; then
  if [[ "$direct_body" == *"jusnity-support-desk-lab"* ]]; then
    echo "FAIL: this lab still answers on the direct backend port ${DIRECT_PORT}" >&2
    exit 1
  fi
  echo "NOTE: port ${DIRECT_PORT} is in use by another program (not this lab; curl exit ${direct_rc}). The Docker port settings above are the main check."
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
owner_roles="$(db_sql "SELECT count(*) FROM pg_roles WHERE rolname = 'desk_owner';")"
if [[ "$owner_roles" != "0" ]]; then
  echo "FAIL: the old owner role desk_owner still exists (count=${owner_roles})" >&2
  exit 1
fi
super_logins="$(db_sql "SELECT coalesce(string_agg(rolname, ','), '') FROM pg_roles WHERE rolsuper AND rolcanlogin AND rolname <> 'postgres';")"
if [[ -n "$super_logins" ]]; then
  echo "FAIL: superuser login roles other than postgres exist: ${super_logins}" >&2
  exit 1
fi

pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status") if l.startswith("Uid:")][0])' | tr -d ' \r\n')"
if [[ "$pid1_uid" != "10001" ]]; then
  echo "FAIL: app PID 1 should run as uid 10001, got '${pid1_uid}'" >&2
  exit 1
fi

# 管理ユーザー postgres の固定パスワード（docker-compose.yml に書いてある値）を取り出し、app から試す
admin_pw="$(docker compose config --format json | python3 -c 'import sys,json; print(json.load(sys.stdin)["services"]["db"]["environment"]["POSTGRES_PASSWORD"])')"
if [[ -z "$admin_pw" ]]; then
  echo "FAIL: could not read POSTGRES_PASSWORD from the compose configuration" >&2
  exit 1
fi

docker compose exec -T app python3 - "$admin_pw" <<'PY'
import os, sys, psycopg
from psycopg.conninfo import conninfo_to_dict

admin_pw = sys.argv[1]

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
    if "master_key" in k.lower() or "master_key" in v.lower() or "desk_owner" in v or admin_pw in v:
        sys.exit(f"FAIL: environment variable {k} carries storage key, owner-role or admin material")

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

dsn = os.environ["DATABASE_URL"]
with psycopg.connect(dsn, autocommit=True) as conn:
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

def expect_rejected(label, **override):
    params = conninfo_to_dict(dsn)
    params.update(override)
    try:
        psycopg.connect(connect_timeout=5, **params).close()
    except psycopg.OperationalError as exc:
        if "pg_hba.conf rejects connection" not in str(exc):
            sys.exit(f"FAIL: {label} failed for an unexpected reason: {exc}")
        return
    sys.exit(f"FAIL: {label} unexpectedly connected")

# 同じ db:5432 に、管理ユーザー postgres の固定パスワードで入れないこと（db の中からだけ入れる）
expect_rejected("admin login from the app", user="postgres", password=admin_pw)
expect_rejected("admin login from the app to the postgres DB", user="postgres", password=admin_pw, dbname="postgres")
# アプリのロールも、業務の DB 以外には入れないこと
expect_rejected("app role login to the postgres DB", dbname="postgres")
# main にあった管理ロールの接続情報では入れないこと
expect_rejected("old owner-role credentials", user="desk_owner", password="desk_owner_demo_pass")
print(f"PASS [3] (db): role desk_upload_app is not superuser, {len(denied)} out-of-scope operations denied with 42501; "
      "postgres with the published admin password, the old owner role and the app role on another DB are refused from the app.")
PY
echo "PASS [3]: only gateway is published on 127.0.0.1:${PORT}, the lab does not answer on direct port ${DIRECT_PORT}, db reachable only from app, PID 1 uid=10001, tokens stored as SHA-256, no settings file or storage key in the app, admin login only inside db."

echo "=== [4] Layer 4: every upload and download in this run is recorded 1-to-1, without content or tokens ==="
db_sql "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor_account_id, endpoint_kind, object_ref, decision, reason_code, size_bytes FROM upload_audit_logs WHERE log_id > ${start_max_id} ORDER BY log_id) t;" > "$TMP_DIR/new_audits.json"

python3 - "$TMP_DIR" "$PNG_NAME" "$PDF_NAME" "$EXACT_NAME" "$PROBE_DIRECT" "$PROBE_SAVE_AS" "$PROBE_LEDGERLESS" "$TOKEN_NAME" "$TOKEN_A" <<'PY'
import hashlib, json, pathlib, sys

d = pathlib.Path(sys.argv[1])
png_name, pdf_name, exact_name, probe_direct, probe_save_as, probe_ledgerless, token_name, token = sys.argv[2:10]
size = {n: (d / n).stat().st_size for n in ("photo.png", "manual.pdf", "plain.txt", "exact.png", "over.png")}
raw = (d / "new_audits.json").read_text(encoding="utf-8")
rows = json.loads(raw)

def h(name):
    """利用者が送った名前は、記録には SHA-256 の先頭16桁だけが残る。"""
    return "client-sha256-" + hashlib.sha256(name.encode("utf-8")).hexdigest()[:16]

expected = [
    (1, "upload", png_name, "allowed", "stored", size["photo.png"]),
    (2, "upload", pdf_name, "allowed", "stored", size["manual.pdf"]),
    (1, "upload", exact_name, "allowed", "stored", size["exact.png"]),
    (1, "upload", h("note.labx"), "denied_validation", "file_type_not_allowed", size["plain.txt"]),
    (1, "upload", h("photo.png.labx"), "denied_validation", "file_type_not_allowed", size["photo.png"]),
    (1, "upload", h("NOTE.LABX"), "denied_validation", "file_type_not_allowed", size["plain.txt"]),
    (1, "upload", h("photo.png"), "denied_validation", "unexpected_form_field", 0),
    (1, "upload", h("fake.png"), "denied_validation", "content_mismatch", size["plain.txt"]),
    (1, "upload", h("swap.pdf"), "denied_validation", "content_mismatch", size["photo.png"]),
    (1, "upload", h("over.png"), "denied_validation", "file_too_large", size["over.png"]),
    (1, "upload", h("empty.png"), "denied_validation", "empty_file", 0),
    (1, "upload", h(token_name), "denied_validation", "file_type_not_allowed", size["plain.txt"]),
    (None, "upload", "-", "denied_unauthenticated", "authentication_required", 0),
    (None, "upload", "-", "denied_unauthenticated", "authentication_required", 0),
    (1, "download", png_name, "allowed", "served", size["photo.png"]),
    (2, "download", pdf_name, "allowed", "served", size["manual.pdf"]),
    (None, "download", png_name, "denied_unauthenticated", "authentication_required", 0),
    (None, "download", png_name, "denied_unauthenticated", "authentication_required", 0),
    (1, "download", pdf_name, "denied_tenant", "tenant_mismatch", 0),
    (1, "download", h(probe_direct), "not_found", "not_found", 0),
    (1, "download", h(probe_save_as), "not_found", "not_found", 0),
    (1, "download", probe_ledgerless, "not_found", "not_found", 0),
    (None, "download", h(token), "denied_unauthenticated", "authentication_required", 0),
]
actual = [(r["actor_account_id"], r["endpoint_kind"], r["object_ref"], r["decision"], r["reason_code"], r["size_bytes"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch!\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")

for secret in ("tok_", "operator_alpha", "Bearer", "invalid_token", "LAB-NOT-AN-IMAGE", "LAB-DIRECT-PROBE", "%PDF", "IHDR", ".labx", "LABX"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive, client-supplied or content value '{secret}' leaked into upload_audit_logs")

print(f"PASS [4]: all {len(actual)} upload/download requests that reached the app matched 1-to-1 in upload_audit_logs; "
      "client-supplied names are kept only as SHA-256 prefixes, with no token or file content.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
