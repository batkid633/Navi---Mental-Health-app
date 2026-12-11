# Clean base: do not inherit unreviewed datasets or credentials from old images.
FROM python:3.12-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential libsndfile1 ffmpeg \
    && rm -rf /var/lib/apt/lists/*
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && \
    python -m nltk.downloader vader_lexicon
COPY *.py ./
COPY sentiment/ ./sentiment/
COPY ml/ ./ml/
# The upload/build allowlists exclude data and trained artifacts. Approved weights
# are fetched by managed identity from a pinned GCS bundle when serving needs them.
RUN mkdir -p logs data ml/models user_runtime_data && \
    useradd --create-home --uid 10001 navi && chown -R navi:navi /app
USER navi
ENV PORT=8080 PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
EXPOSE 8080
CMD ["sh", "-c", "exec uvicorn app:app --host 0.0.0.0 --port ${PORT} --workers 1 --limit-concurrency 8"]
