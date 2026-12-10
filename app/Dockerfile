FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# L3：非 root の実行ユーザー。
RUN groupadd -r -g 10001 appuser && useradd -r -u 10001 -g appuser -s /usr/sbin/nologin appuser

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# コードは root の持ち物のまま置く（実行ユーザーからは書き換えられない）。
COPY main.py .

# L2：保存先は /app の外。実行時は compose が noexec の一時領域をここに重ねる。
RUN mkdir -p /var/lab-uploads && chown appuser:appuser /var/lab-uploads && chmod 0750 /var/lab-uploads

USER 10001:10001
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
