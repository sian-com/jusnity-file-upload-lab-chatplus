"""教材用の最小サポートデスク管理アプリ（修正版 solution）。

ファイルアップロードの検査のすり抜けと、その先の構造を4つの層で直した解答。
- L1 受付の検査：保存名を利用者の入力から決めない。知らない項目は断る。拡張子の
  許可リストと中身（マジックバイト）の両方を確かめ、空・大きすぎるものも断る。
- L2 置き場と処理：保存名はサーバーが作り、/app の外の実行できない領域に置く。
  配信は担当者の認証を確かめ、その担当者の利用企業の台帳にある保存名だけを固定の
  Content-Type と nosniff で返す。拡張子でサーバー側の処理に回す経路は持たない。
- L3 接続情報と最小権限：接続情報は最小権限ロールのものだけを環境変数で受け取る
  （docker-compose.yml・db/init.sql・Dockerfile 側で非 root・権限の絞り込みを行う）。
- L4 検知と記録：受付・拒否・配信を、中身やトークンを入れずに upload_audit_logs へ残す。
  認証できた要求は担当者（主体）つきで残す。未認証の要求は主体を特定できないので空。
  利用者が送った名前（ファイル名・URL の名前）は、サーバーが作った保存名の形でなければ
  そのまま残さず、SHA-256 の先頭16桁だけを残す（名前に紛れたトークンなどを記録に写さない）。
  記録できないときは処理そのものを失敗にする。

アップロードされたファイルの中身は、形式の判定に先頭の数バイトを見るだけで、
解釈も実行もしない。
"""
import hashlib
import os
import pathlib
import re
import uuid

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse
from starlette.datastructures import UploadFile

app = FastAPI(title="lab_support_desk (hardened)", docs_url=None, redoc_url=None, openapi_url=None)

SERVICE_ID = "jusnity-support-desk-lab"
VARIANT = "hardened-solution"

DATABASE_URL = os.environ["DATABASE_URL"]
UPLOAD_DIR = pathlib.Path(os.environ.get("LAB_UPLOAD_DIR", "/var/lab-uploads"))

MAX_UPLOAD_BYTES = 1024 * 1024
MAX_REQUEST_BYTES = 2 * 1024 * 1024

# 許可する形式：判定した種類 → 固定の Content-Type と、名乗ってよい拡張子
KINDS = {
    "png": {"media_type": "image/png", "suffixes": {".png"}},
    "jpg": {"media_type": "image/jpeg", "suffixes": {".jpg", ".jpeg"}},
    "gif": {"media_type": "image/gif", "suffixes": {".gif"}},
    "pdf": {"media_type": "application/pdf", "suffixes": {".pdf"}},
}
ALLOWED_SUFFIXES = set().union(*(k["suffixes"] for k in KINDS.values()))
STORED_NAME_RE = re.compile(r"[0-9a-f]{32}\.(png|jpg|gif|pdf)")
LABEL_UNSAFE_RE = re.compile(r"[^A-Za-z0-9._-]")


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def db_connect(autocommit: bool = True):
    return psycopg.connect(DATABASE_URL, autocommit=autocommit)


def safe_label(text: str) -> str:
    """台帳に残す元の名前。英数字と . _ - 以外を _ に替え、80字までにする。"""
    label = LABEL_UNSAFE_RE.sub("_", text or "")[:80]
    return label or "-"


def audit_ref(text: str) -> str:
    """L4：記録に残す対象の名前。

    サーバーが作った保存名（32桁の16進＋拡張子）だけはそのまま残す。利用者が送った
    それ以外の名前（ファイル名・URL の名前）は、中身を写さず SHA-256 の先頭16桁にする。
    同じ名前の試行は同じ値になるので追えるが、名前に紛れた文字列（トークンなど）は残らない。
    """
    if not text or text == "-":
        return "-"
    if STORED_NAME_RE.fullmatch(text):
        return text
    return "client-sha256-" + sha256_hex(text.encode("utf-8", "surrogateescape"))[:16]


def detect_kind(data: bytes) -> str | None:
    """中身の先頭（マジックバイト）で形式を判定する。Content-Type ヘッダーは信用しない。"""
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if data[:3] == b"\xff\xd8\xff":
        return "jpg"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "gif"
    if data[:5] == b"%PDF-":
        return "pdf"
    return None


def current_account(request: Request):
    auth = request.headers.get("authorization", "")
    if not auth.lower().startswith("bearer "):
        return None
    token = auth[7:].strip()
    if not token:
        return None
    with db_connect() as conn:
        row = conn.execute(
            "SELECT account_id, tenant_id FROM operator_accounts WHERE token_sha256 = %s",
            (sha256_hex(token.encode("utf-8")),),
        ).fetchone()
    if row is None:
        return None
    return {"account_id": row[0], "tenant_id": row[1]}


AUDIT_SQL = (
    "INSERT INTO upload_audit_logs (actor_account_id, endpoint_kind, object_ref, decision, reason_code, size_bytes)"
    " VALUES (%s, %s, %s, %s, %s, %s)"
)


def write_audit(conn, actor_id, endpoint_kind, object_ref, decision, reason_code, size_bytes=0):
    """L4：誰が・どの入口で・何を・どう判定されたかを残す。中身とトークンは入れない。
    actor_id は認証できた担当者。未認証の要求では主体を特定できないので None（空）になる。"""
    conn.execute(AUDIT_SQL, (actor_id, endpoint_kind, audit_ref(object_ref), decision, reason_code, int(size_bytes)))


def refuse(status: int, reason: str, *, actor_id, endpoint_kind: str, object_ref: str, decision: str,
           size_bytes: int = 0, audit_reason: str | None = None):
    """断った事実を記録してから応答する。記録できなければ 500 にする（記録の抜けを作らない）。
    応答に返す理由（reason）と記録に残す理由（audit_reason）は分けられる。"""
    try:
        with db_connect() as conn:
            write_audit(conn, actor_id, endpoint_kind, object_ref, decision, audit_reason or reason, size_bytes)
    except Exception:
        return JSONResponse(status_code=500, content={"detail": "audit_unavailable"})
    return JSONResponse(status_code=status, content={"detail": reason})


@app.get("/health")
def health():
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT}


@app.get("/ready")
def ready():
    try:
        with db_connect() as conn:
            tenants = conn.execute("SELECT count(*) FROM tenant_companies").fetchone()[0]
    except Exception:
        return JSONResponse(status_code=503, content={"status": "starting", "service": SERVICE_ID})
    return {"status": "ready", "service": SERVICE_ID, "variant": VARIANT, "tenants_seeded": tenants}


@app.get("/", response_class=HTMLResponse)
def index():
    # この教材の API は担当者のトークンを Authorization ヘッダーで受け取る。ブラウザの
    # フォームはこのヘッダーを付けられないため、画面からの送信は用意していない。
    return (
        "<!doctype html><meta charset='utf-8'><title>lab_support_desk</title>"
        "<h1>lab_support_desk</h1>"
        "<p>架空データだけを使うローカル学習用の管理画面です。</p>"
        "<p>添付できる形式：PNG / JPEG / GIF / PDF（1MiB まで）</p>"
        "<p>アップロードと配信には、担当者のトークンを <code>Authorization: Bearer</code> ヘッダーで付ける必要があります。"
        "ブラウザのフォームではこのヘッダーを付けられないため、この画面から送る機能はありません。"
        "手元で試すときは次のように curl で送ってください（教材用の固定デモトークン）。</p>"
        "<pre>curl -H 'Authorization: Bearer tok_operator_alpha' -F 'file=@photo.png' http://127.0.0.1:18580/api/uploads</pre>"
    )


@app.get("/api/uploads")
def list_uploads(request: Request):
    account = current_account(request)
    if account is None:
        return JSONResponse(status_code=401, content={"detail": "authentication_required"})
    with db_connect() as conn:
        rows = conn.execute(
            "SELECT stored_name, media_type, size_bytes FROM upload_records WHERE tenant_id = %s ORDER BY upload_id",
            (account["tenant_id"],),
        ).fetchall()
    # 保存先は一時領域なので、app を作り直すとファイルだけが消え、台帳の行が残ることがある。
    # 実体の無い行は一覧に出さず、件数だけを missing_files で知らせる（台帳と保存先は
    # docker compose down -v で一緒に初期化する）。
    items, missing = [], 0
    for r in rows:
        if (UPLOAD_DIR / r[0]).is_file():
            items.append({"name": r[0], "media_type": r[1], "size_bytes": r[2], "url": f"/files/{r[0]}"})
        else:
            missing += 1
    return {"count": len(items), "items": items, "missing_files": missing}


@app.post("/api/uploads")
async def upload_file(request: Request):
    account = current_account(request)
    if account is None:
        return refuse(401, "authentication_required", actor_id=None, endpoint_kind="upload",
                      object_ref="-", decision="denied_unauthenticated")
    actor_id = account["account_id"]

    def refuse_upload(status: int, reason: str, object_ref: str = "-", size_bytes: int = 0):
        return refuse(status, reason, actor_id=actor_id, endpoint_kind="upload",
                      object_ref=object_ref, decision="denied_validation", size_bytes=size_bytes)

    declared = request.headers.get("content-length", "")
    if declared.isdigit() and int(declared) > MAX_REQUEST_BYTES:
        return refuse_upload(413, "request_too_large")

    try:
        form = await request.form(max_files=1, max_fields=4)
    except Exception:
        return refuse_upload(400, "invalid_form")

    try:
        items = form.multi_items()
        uploads = [value for key, value in items if key == "file"]
        if len(uploads) != 1 or not isinstance(uploads[0], UploadFile):
            return refuse_upload(422, "file_required")
        upload = uploads[0]
        original = os.path.basename(upload.filename or "")

        # L1：受け付ける項目は file だけ。保存名を指定する項目などは、中身を見ずに断る
        # （検査していない値を保存に使う道を作らない）。
        if any(key != "file" for key, _ in items):
            return refuse_upload(422, "unexpected_form_field", original)

        data = await upload.read(MAX_UPLOAD_BYTES + 1)
        size = upload.size if upload.size is not None else len(data)
    finally:
        await form.close()

    if size == 0:
        return refuse_upload(422, "empty_file", original)
    if size > MAX_UPLOAD_BYTES or len(data) > MAX_UPLOAD_BYTES:
        return refuse_upload(413, "file_too_large", original, size)

    # L1：拡張子は許可リストで確かめる（保存にはこの拡張子を使わない）。
    suffix = pathlib.Path(original).suffix.lower()
    if suffix not in ALLOWED_SUFFIXES:
        return refuse_upload(415, "file_type_not_allowed", original, size)

    # L1：中身で形式を判定し、名乗った拡張子と合わなければ断る。
    kind = detect_kind(data)
    if kind is None or suffix not in KINDS[kind]["suffixes"]:
        return refuse_upload(415, "content_mismatch", original, size)

    # L2：保存名はサーバーが作る（推測できない名前＋判定した形式の拡張子）。
    stored_name = f"{uuid.uuid4().hex}.{kind}"
    media_type = KINDS[kind]["media_type"]
    path = UPLOAD_DIR / stored_name
    try:
        with open(path, "xb") as fh:
            fh.write(data)
        os.chmod(path, 0o640)
        # 台帳と記録を同じトランザクションで書く（どちらかが欠けたら全体を取り消す）。
        with db_connect(autocommit=False) as conn:
            conn.execute(
                "INSERT INTO upload_records (tenant_id, account_id, original_name, stored_name, media_type, size_bytes, sha256_hex)"
                " VALUES (%s, %s, %s, %s, %s, %s, %s)",
                (account["tenant_id"], actor_id, safe_label(original), stored_name, media_type, size, sha256_hex(data)),
            )
            write_audit(conn, actor_id, "upload", stored_name, "allowed", "stored", size)
    except Exception:
        path.unlink(missing_ok=True)
        return JSONResponse(status_code=500, content={"detail": "storage_failed"})

    return {"status": "stored", "name": stored_name, "url": f"/files/{stored_name}", "media_type": media_type, "size_bytes": size}


@app.get("/files/{name}")
def serve_file(name: str, request: Request):
    # L2：配信も担当者の認証を確かめる（保存名を知っているだけでは取れない）。
    # 未認証は、ファイルを探しに行く前に断って記録する。
    account = current_account(request)
    if account is None:
        return refuse(401, "authentication_required", actor_id=None, endpoint_kind="download",
                      object_ref=name, decision="denied_unauthenticated")
    actor_id = account["account_id"]

    def not_found(decision: str = "not_found", audit_reason: str = "not_found"):
        return refuse(404, "not_found", actor_id=actor_id, endpoint_kind="download",
                      object_ref=name, decision=decision, audit_reason=audit_reason)

    # L2：サーバーが作った保存名の形でなければ、ファイルを探しにも行かない。
    if not STORED_NAME_RE.fullmatch(name):
        return not_found()
    with db_connect() as conn:
        row = conn.execute(
            "SELECT tenant_id, media_type, size_bytes FROM upload_records WHERE stored_name = %s", (name,)
        ).fetchone()
    path = UPLOAD_DIR / name
    if row is None or not path.is_file():
        return not_found()
    # L2：ほかの利用企業のファイルは、無いものと同じ応答（404）にして、あるかどうかも教えない。
    # 記録には、利用企業の照合で断ったことを残す。
    if row[0] != account["tenant_id"]:
        return not_found("denied_tenant", "tenant_mismatch")

    try:
        with db_connect() as conn:
            write_audit(conn, actor_id, "download", name, "allowed", "served", row[2])
    except Exception:
        return JSONResponse(status_code=500, content={"detail": "audit_unavailable"})

    # L2：台帳にある固定の Content-Type で、添付として返す。サーバー側の処理には回さない。
    return FileResponse(
        path,
        media_type=row[1],
        headers={
            "X-Content-Type-Options": "nosniff",
            "Content-Disposition": f'attachment; filename="{name}"',
            "Cache-Control": "no-store",
        },
    )
