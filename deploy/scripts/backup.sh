#!/bin/sh
# Database backup to ./backups (run from the deploy folder).
#   sh scripts/backup.sh
# Keeps the last 14 dumps. Example cron (daily 03:00):
#   0 3 * * * cd /opt/kmila && sh scripts/backup.sh >> backups/backup.log 2>&1
set -eu
cd "$(dirname "$0")/.."
mkdir -p backups

FILE="kmila-$(date +%Y%m%d-%H%M).dump"
docker compose exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > "backups/$FILE"
echo "Backup: backups/$FILE ($(du -h "backups/$FILE" | cut -f1))"

ls -1t backups/kmila-*.dump | tail -n +15 | xargs -r rm --
