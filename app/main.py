"""教材用の最小サポートデスク管理アプリ（脆弱性のある構成 main）。

公式発表にある構造（ファイル形式を限定する検査があったのに、特定の操作をしたとき
だけ検査の外のファイルを置けた。第三者は不正なプログラムを設置し、接続に必要な
情報を取得した）を、架空データだけのローカル環境で安全に学ぶための最小アプリ。
設置されたプログラムが実行されたか、取得とどう関わったかは公表されていない。
このアプリの「置かれたファイルがサーバー側の処理の対象になり、その場所から
接続情報のファイルに手が届く」というつながりは、教材用に創作した構成。

安全のための決まり：アップロードされたファイルの中身は決して解釈・実行しない。
「置けたファイルがサーバー側の処理対象になる」構造は、中身を読まずに固定の無害な
目印（LAB-EXEC-MARKER）を返すだけの処理で表す。接続情報の値そのものは返さない。
"""
import configparser
import hashlib
import os
import pathlib

import psycopg
from fastapi import FastAPI, File, Form, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, PlainTextResponse

app = FastAPI(title="lab_support_desk (vulnerable)", docs_url=None, redoc_url=None, openapi_url=None)

SERVICE_ID = "jusnity-support-desk-lab"
VARIANT = "vulnerable-main"
BASE_DIR = pathlib.Path(__file__).resolve().parent

# 設計上の穴（L3 接続情報の層）：データベースとストレージへの接続に必要な情報を、
# アプリと同じツリーの中の平文ファイルから読む。接続ロールは SUPERUSER。
SETTINGS_PATH = BASE_DIR / "conf" / "desk_settings.ini"
_settings = configparser.ConfigParser()
_settings.read(SETTINGS_PATH, encoding="utf-8")
DATABASE_URL = _settings["database"]["url"]

# 設計上の穴（L2 置き場と処理の層）：保存先が、アプリが配信する公開領域の中にあり、
# コードと同じ /app の内側にある。
UPLOAD_DIR = BASE_DIR / "public" / "files"
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)

# ファイル形式を限定する検査で許可している拡張子。
ALLOWED_SUFFIXES = {".png", ".jpg", ".jpeg", ".gif", ".pdf"}

# サーバーが「サーバー側で処理する種類」とみなす拡張子（教材用の目印。実在の言語の
# 処理系には渡さない）。
PROCESSED_SUFFIX = ".labx"


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def db_connect():
    return psycopg.connect(DATABASE_URL, autocommit=True)


def current_account(request: Request):
    """Bearer トークンから担当者アカウントを引く。侵入の経緯は公式に公表されていない
    ため、ラボではログイン済みの担当者がアップロードする前提にしている。"""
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


def lab_processing_marker(path: pathlib.Path) -> str:
    """教材用の無害な「サーバー側処理」の目印。

    ファイルの中身は解釈しない（バイト長と SHA-256 を数えるだけ）。OS コマンドの実行、
    eval、中身による分岐は一切しない。サーバー側で処理される場所からは接続情報の
    ファイルに手が届く、という構造を示すために、設定ファイルが読めるかどうかと
    キーの名前だけを返す（値は返さない）。
    """
    data = path.read_bytes()
    readable = os.access(SETTINGS_PATH, os.R_OK)
    keys = ",".join(f"{sec}.{key}" for sec in _settings.sections() for key in _settings[sec]) if readable else "-"
    return (
        "LAB-EXEC-MARKER server-side-processed"
        f" size={len(data)} sha256={sha256_hex(data)}"
        f" run_uid={os.getuid()}"
        f" settings_file_readable={'yes' if readable else 'no'}"
        f" settings_keys={keys}"
    )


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
    # 通常の送り方はファイル（項目 file）だけを送る。保存名を指定する項目 save_as は案内に無い。
    # この教材の API は担当者のトークンを Authorization ヘッダーで受け取る。ブラウザの
    # フォームはこのヘッダーを付けられないため、画面からの送信は用意していない。
    return (
        "<!doctype html><meta charset='utf-8'><title>lab_support_desk</title>"
        "<h1>lab_support_desk</h1>"
        "<p>架空データだけを使うローカル学習用の管理画面です。</p>"
        "<p>添付できる形式：PNG / JPEG / GIF / PDF</p>"
        "<p>アップロードには、担当者のトークンを <code>Authorization: Bearer</code> ヘッダーで付ける必要があります。"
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
    items = [{"name": r[0], "media_type": r[1], "size_bytes": r[2], "url": f"/files/{r[0]}"} for r in rows]
    return {"count": len(items), "items": items}


@app.post("/api/uploads")
async def upload_file(request: Request, file: UploadFile = File(...), save_as: str | None = Form(None)):
    account = current_account(request)
    if account is None:
        return JSONResponse(status_code=401, content={"detail": "authentication_required"})

    # ファイル形式を限定する検査（従前からある）：送られたファイル名の拡張子を見る。
    original = os.path.basename(file.filename or "")
    if pathlib.Path(original).suffix.lower() not in ALLOWED_SUFFIXES:
        return JSONResponse(status_code=415, content={"detail": "file_type_not_allowed"})

    data = await file.read()

    # 脆弱性（L1 受付の検査の層）：検査したのは「送られたファイル名」だけ。実際の保存に
    # 使う名前は、画面からは送られない別の項目 save_as で上書きでき、そちらは検査して
    # いない（検査した値と使う値が違う）。中身が拡張子と合っているかも見ていない。
    name = os.path.basename(save_as) if save_as else original
    if name in ("", ".", ".."):
        name = original

    # 脆弱性（L2）：送られた名前のまま、公開領域の中に保存する。
    (UPLOAD_DIR / name).write_bytes(data)

    media_type = file.content_type or "application/octet-stream"
    with db_connect() as conn:
        conn.execute(
            "INSERT INTO upload_records (tenant_id, account_id, original_name, stored_name, media_type, size_bytes, sha256_hex)"
            " VALUES (%s, %s, %s, %s, %s, %s, %s)",
            (account["tenant_id"], account["account_id"], original, name, media_type, len(data), sha256_hex(data)),
        )
    # 脆弱性（L4 検知と記録の層）：受け付けた・断ったの記録を upload_audit_logs に残していない。
    return {"status": "stored", "name": name, "url": f"/files/{name}", "media_type": media_type, "size_bytes": len(data)}


@app.get("/files/{name}")
def serve_file(name: str):
    path = UPLOAD_DIR / os.path.basename(name)
    if not path.is_file():
        return JSONResponse(status_code=404, content={"detail": "not_found"})
    # 脆弱性（L2）：公開領域に置かれたファイルを配るとき、サーバー側で処理する種類の
    # 拡張子なら、サーバー側の処理（教材用の無害な目印）に回してしまう。
    if path.suffix == PROCESSED_SUFFIX:
        return PlainTextResponse(lab_processing_marker(path))
    return FileResponse(path)
