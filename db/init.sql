-- 教材用の架空データ（実在の企業・個人・認証情報とは関係ありません）。
-- 脆弱性のある構成 main：アプリの接続ロール desk_owner が SUPERUSER で、すべての表を読める（L3）。

CREATE ROLE desk_owner LOGIN SUPERUSER PASSWORD 'desk_owner_demo_pass';

-- 利用企業（架空）
CREATE TABLE tenant_companies (
    tenant_id    INTEGER PRIMARY KEY,
    tenant_code  TEXT NOT NULL UNIQUE,
    company_name TEXT NOT NULL
);

-- 利用企業の担当者アカウント（教材用の固定デモトークンを SHA-256 で保管）
CREATE TABLE operator_accounts (
    account_id   INTEGER PRIMARY KEY,
    tenant_id    INTEGER NOT NULL REFERENCES tenant_companies(tenant_id),
    display_name TEXT NOT NULL,
    token_sha256 TEXT NOT NULL UNIQUE
);

-- 利用企業が預かっている問い合わせ者の情報（架空の個人データ）
CREATE TABLE visitor_inquiries (
    inquiry_id    INTEGER PRIMARY KEY,
    tenant_id     INTEGER NOT NULL REFERENCES tenant_companies(tenant_id),
    visitor_name  TEXT NOT NULL,
    visitor_email TEXT NOT NULL,
    visitor_phone TEXT NOT NULL,
    message_body  TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 保管ファイルの台帳（教材では外部ストレージの代わりに表で表す）
CREATE TABLE archive_objects (
    object_id    INTEGER PRIMARY KEY,
    tenant_id    INTEGER NOT NULL REFERENCES tenant_companies(tenant_id),
    object_key   TEXT NOT NULL,
    content_note TEXT NOT NULL
);

-- 内部の秘密（教材用の固定デモ値）
CREATE TABLE integration_secrets (
    secret_name  TEXT PRIMARY KEY,
    secret_value TEXT NOT NULL
);

-- アップロードされたファイルの台帳
CREATE TABLE upload_records (
    upload_id     BIGSERIAL PRIMARY KEY,
    tenant_id     INTEGER NOT NULL REFERENCES tenant_companies(tenant_id),
    account_id    INTEGER NOT NULL REFERENCES operator_accounts(account_id),
    original_name TEXT NOT NULL,
    stored_name   TEXT NOT NULL,
    media_type    TEXT NOT NULL,
    size_bytes    INTEGER NOT NULL,
    sha256_hex    TEXT NOT NULL,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- アップロードと配信の記録（main では表はあるが、アプリは何も書かない。L4）
CREATE TABLE upload_audit_logs (
    log_id           BIGSERIAL PRIMARY KEY,
    actor_account_id INTEGER,
    endpoint_kind    TEXT NOT NULL,
    object_ref       TEXT NOT NULL,
    decision         TEXT NOT NULL,
    reason_code      TEXT NOT NULL,
    size_bytes       INTEGER NOT NULL DEFAULT 0,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO tenant_companies (tenant_id, tenant_code, company_name) VALUES
    (1, 'tenant-a', 'サンプル商事株式会社'),
    (2, 'tenant-b', 'デモ物流株式会社'),
    (3, 'tenant-c', 'テスト工業株式会社');

INSERT INTO operator_accounts (account_id, tenant_id, display_name, token_sha256) VALUES
    (1, 1, '担当者A（サンプル商事）', encode(sha256('tok_operator_alpha'::bytea), 'hex')),
    (2, 2, '担当者B（デモ物流）',     encode(sha256('tok_operator_bravo'::bytea), 'hex'));

INSERT INTO visitor_inquiries (inquiry_id, tenant_id, visitor_name, visitor_email, visitor_phone, message_body) VALUES
    (101, 1, '山田 太郎', 'taro.yamada@example.invalid',   '090-0000-0011', '注文した商品の配送日を変えたいです。住所は東京都サンプル区1-2-3です。'),
    (102, 1, '佐藤 花子', 'hanako.sato@example.invalid',   '090-0000-0012', '請求書の宛名を直してください。'),
    (103, 2, '鈴木 一郎', 'ichiro.suzuki@example.invalid', '090-0000-0013', '荷物の再配達を頼みたいです。'),
    (104, 2, '高橋 美咲', 'misaki.takahashi@example.invalid', '090-0000-0014', '集荷の時間帯を教えてください。'),
    (105, 3, '田中 健太', 'kenta.tanaka@example.invalid',  '090-0000-0015', '見積もりの条件を確認したいです。');

INSERT INTO archive_objects (object_id, tenant_id, object_key, content_note) VALUES
    (201, 1, 'exports/tenant-a/inquiry-log-2026-10.csv', '架空の問い合わせ履歴の書き出し（氏名・メールを含む想定）'),
    (202, 2, 'exports/tenant-b/inquiry-log-2026-10.csv', '架空の問い合わせ履歴の書き出し（氏名・電話を含む想定）'),
    (203, 3, 'exports/tenant-c/inquiry-log-2026-10.csv', '架空の問い合わせ履歴の書き出し（氏名・メールを含む想定）');

INSERT INTO integration_secrets (secret_name, secret_value) VALUES
    ('storage_master_key',   'demo_storage_master_key_lab_b2_16'),
    ('backup_passphrase',    'demo_backup_passphrase_lab_b2_16');
