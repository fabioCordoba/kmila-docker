# Django API + Celery worker/beat (same image, different command).
# Build context: ../kmila-backend (see docker-compose.yml).
FROM python:3.13-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /code

# Dependencies first so Docker caches them between code changes.
COPY requirements.txt .
RUN pip install -r requirements.txt gunicorn==23.0.0

COPY . .

# Entrypoint lives in this infra folder, not in the backend repo.
COPY --from=infra backend/entrypoint.sh /usr/local/bin/entrypoint.sh

# Unprivileged user. media/ and static/ must exist (and be owned by it) so the
# named volumes inherit the right permissions.
RUN useradd --create-home --uid 1000 kmila \
    && mkdir -p /code/media /code/static \
    && sed -i 's/\r$//' /usr/local/bin/entrypoint.sh \
    && chmod +x /usr/local/bin/entrypoint.sh \
    && chown -R kmila:kmila /code
USER kmila

EXPOSE 8000

ENTRYPOINT ["entrypoint.sh"]
CMD ["gunicorn", "kmila.wsgi:application", "--bind", "0.0.0.0:8000", "--workers", "3", "--timeout", "60", "--access-logfile", "-"]
