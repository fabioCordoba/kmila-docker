#!/bin/sh
# Startup for the Django image. Only the `backend` service sets
# RUN_MIGRATIONS=true, so worker and beat never race on migrations.
set -e

echo "Esperando a PostgreSQL en ${DATABASE_HOST}:${DATABASE_PORT:-5432}..."
python - <<'PY'
import os, sys, time
import psycopg2

for attempt in range(60):
    try:
        psycopg2.connect(
            host=os.environ["DATABASE_HOST"],
            port=os.environ.get("DATABASE_PORT", "5432"),
            dbname=os.environ["DATABASE_NAME"],
            user=os.environ["DATABASE_USER"],
            password=os.environ.get("DATABASE_PASSWORD", ""),
        ).close()
        sys.exit(0)
    except psycopg2.OperationalError:
        time.sleep(1)
print("PostgreSQL no respondió en 60 s", file=sys.stderr)
sys.exit(1)
PY

if [ "${RUN_MIGRATIONS:-false}" = "true" ]; then
    # The backend repo does not ship migrations yet. Generating them on startup
    # is fine for a NEW database; for an existing one, commit the real
    # migrations to the repo and set AUTO_MAKEMIGRATIONS=false (see README).
    if [ "${AUTO_MAKEMIGRATIONS:-false}" = "true" ]; then
        python manage.py makemigrations --noinput
    fi
    python manage.py migrate --noinput
    if [ "${RUN_COLLECTSTATIC:-true}" = "true" ]; then
        python manage.py collectstatic --noinput --verbosity 0
    fi
fi

exec "$@"
