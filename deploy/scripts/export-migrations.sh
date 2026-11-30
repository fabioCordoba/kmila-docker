#!/bin/sh
# Exports the Django migrations that production actually uses, so they can be
# committed to kmila-backend. Run it ON THE SERVER, where the old backend
# container is running. It only reads: nothing in production is changed.
#
#   sh export-migrations.sh                       # container backend-django-kmila
#   sh export-migrations.sh <backend-container>
#
# Result: kmila-migrations-<date>.tgz in the current folder.
set -eu

C="${1:-backend-django-kmila}"
OUT="kmila-migrations-$(date +%Y%m%d-%H%M)"
APPS="users wallet loan payment"

if ! docker inspect "$C" >/dev/null 2>&1; then
  echo "No existe el contenedor '$C'. Contenedores en marcha:" >&2
  docker ps --format '  {{.Names}}\t{{.Image}}' >&2
  exit 1
fi

mkdir -p "$OUT"

# 1. Migration files inside the container.
for app in $APPS; do
  if docker cp "$C:/code/apps/$app/migrations" "$OUT/$app" 2>/dev/null; then
    rm -rf "$OUT/$app/__pycache__"
  else
    echo "AVISO: $app no tiene carpeta de migraciones en el contenedor" >&2
  fi
done

# 2. What the database says is applied (the source of truth).
docker exec "$C" python manage.py shell -v 0 -c "
from django.db.migrations.recorder import MigrationRecorder as R
for m in R.Migration.objects.order_by('app', 'id'):
    print(m.app, m.name, m.applied.isoformat())
" > "$OUT/applied_in_db.txt"

# 3. Applied vs. files, as Django sees it.
docker exec "$C" python manage.py showmigrations > "$OUT/showmigrations.txt" 2>&1 || true

# 4. Current table columns of the apps (to check the files match the DB).
docker exec "$C" python manage.py shell -v 0 -c "
from django.db import connection
with connection.cursor() as c:
    c.execute('''
        SELECT table_name, column_name, data_type, is_nullable
        FROM information_schema.columns
        WHERE table_schema = 'public'
          AND split_part(table_name, '_', 1) IN ('users', 'wallet', 'loan', 'payment')
        ORDER BY table_name, ordinal_position''')
    for row in c.fetchall():
        print(*row, sep='\t')
" > "$OUT/db_columns.tsv"

tar czf "$OUT.tgz" "$OUT"
rm -rf "$OUT"

echo
echo "Listo: $(pwd)/$OUT.tgz"
echo "Cópialo a tu PC, por ejemplo:"
echo "  scp usuario@servidor:$(pwd)/$OUT.tgz D:/BACKEND/kmila-platform/"
