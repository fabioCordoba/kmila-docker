#!/usr/bin/env bash
# Kmila: migrate a running v2 deployment to this stack (v2.3+), on the server.
#
#   cd /opt/kmila                      # this deploy folder, .env already filled
#   bash scripts/migrate-from-v2.sh --check    # only checks, changes nothing
#   bash scripts/migrate-from-v2.sh            # does the migration (asks first)
#
# What it does:
#   1. Checks everything it can BEFORE stopping anything (images, port, .env,
#      old containers, Postgres version, empty new database).
#   2. Stops the old backend/worker/beat (the old database keeps running).
#   3. Dumps the old database and restores it into the new one.
#   4. Starts the new stack (it applies only the new migrations).
#   5. Compares row counts old vs new, copies the uploaded files (media).
#   If a step fails after the old app was stopped, it stops the new app and
#   starts the old one again. The old database is never modified.
#
# It does NOT touch the host nginx: at the end it prints what to change.
#
# Options:
#   --check   Run only the checks.
#   -y        Do not ask for confirmation.
#
# Old deployment (detected automatically; override if needed):
#   OLD_DB_CONTAINER=kmila-postgres-db          old Postgres container
#   OLD_DB_USER=... OLD_DB_NAME=...              default: that container's env
#   OLD_BACKEND_CONTAINER=backend-django-kmila   where the media files are
#   OLD_APP_CONTAINERS="backend worker beat"     containers to stop
set -Eeuo pipefail

cd "$(dirname "$0")/.."
DEPLOY_DIR="$(pwd)"

CHECK_ONLY=false
ASSUME_YES=false
for arg in "$@"; do
  case "$arg" in
    --check) CHECK_ONLY=true ;;
    -y|--yes) ASSUME_YES=true ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) echo "Opción desconocida: $arg" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------- helpers
c_ok=$'\e[32m'; c_warn=$'\e[33m'; c_err=$'\e[31m'; c_b=$'\e[1m'; c_0=$'\e[0m'
step() { echo; echo "${c_b}==> $*${c_0}"; }
ok()   { echo "  ${c_ok}✔${c_0} $*"; }
warn() { echo "  ${c_warn}!${c_0} $*"; }
die()  { echo "  ${c_err}✘ $*${c_0}" >&2; exit 1; }

env_get() {  # value of KEY in .env (last one wins, quotes stripped)
  local v
  v="$(grep -E "^$1=" .env 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
  printf '%s' "$v"
}

container_exists() { docker inspect "$1" >/dev/null 2>&1; }

wait_healthy() {  # service timeout_seconds
  local svc="$1" limit="$2" waited=0 id status
  while :; do
    id="$(docker compose ps -q "$svc" 2>/dev/null || true)"
    status="$( [ -n "$id" ] && docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || echo missing)"
    case "$status" in
      healthy|running) return 0 ;;   # "running" = no healthcheck defined
      unhealthy|exited|dead) return 1 ;;
    esac
    [ "$waited" -ge "$limit" ] && return 1
    sleep 3; waited=$((waited + 3))
  done
}

# Row counts of the main tables, as "users loans payments wallet".
COUNT_SQL="SELECT (SELECT count(*) FROM users_user)||' '||(SELECT count(*) FROM loan_loan)||' '||(SELECT count(*) FROM payment_payment)||' '||(SELECT count(*) FROM wallet_wallet);"
old_psql() { docker exec "$OLD_DB_CONTAINER" psql -U "$OLD_DB_USER" -d "$OLD_DB_NAME" -tAc "$1"; }
new_psql() { docker compose exec -T db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "$1"' sh "$1"; }

# ---------------------------------------------------------------- 1. checks
step "1/6 Comprobaciones (no se cambia nada)"

command -v docker >/dev/null || die "Docker no está instalado."
docker compose version >/dev/null 2>&1 || die "Falta el plugin 'docker compose' v2."
[ -f .env ] || die "No hay .env en $DEPLOY_DIR. Copia .env.example a .env y rellénalo."
[ -f docker-compose.yml ] || die "Ejecuta el script desde la carpeta de despliegue (la del docker-compose.yml)."
ok "Docker y docker compose disponibles"

for key in POSTGRES_PASSWORD SECRET_KEY ALLOWED_HOSTS CSRF_TRUSTED_ORIGINS; do
  [ -n "$(env_get "$key")" ] || die "Falta $key en .env"
done
ok ".env tiene POSTGRES_PASSWORD, SECRET_KEY, ALLOWED_HOSTS y CSRF_TRUSTED_ORIGINS"
[ -n "$(env_get SENDGRID_API_KEY)$(env_get EMAIL_HOST_PASSWORD)" ] || warn "El correo no está configurado en .env (SENDGRID_API_KEY / EMAIL_HOST_PASSWORD)."
docker compose config -q || die "docker-compose.yml/.env no son válidos (mira el error de arriba)."

# Our compose project must not be the old deployment's project.
PROJECT="${COMPOSE_PROJECT_NAME:-$(docker compose config --format json 2>/dev/null | sed -n 's/^ *"name": *"\([^"]*\)".*/\1/p' | head -n1)}"
PROJECT="${PROJECT:-kmila}"
foreign="$(docker ps -a --filter "label=com.docker.compose.project=$PROJECT" \
  --format '{{.Names}} {{.Label "com.docker.compose.project.working_dir"}}' \
  | awk -v d="$DEPLOY_DIR" '$2 != d {print $1}')"
if [ -n "$foreign" ]; then
  die "Ya hay contenedores del proyecto '$PROJECT' creados desde otra carpeta: $(echo $foreign).
     docker compose los reemplazaría. Usa otro nombre, p. ej.:  COMPOSE_PROJECT_NAME=kmila23 bash $0"
fi
ok "Proyecto compose '$PROJECT' libre"

# Old Postgres container.
if [ -z "${OLD_DB_CONTAINER:-}" ]; then
  mapfile -t pgs < <(docker ps --format '{{.Names}} {{.Image}} {{.Label "com.docker.compose.project"}}' \
    | awk -v p="$PROJECT" '$2 ~ /postgres/ && $3 != p {print $1}')
  if [ "${#pgs[@]}" -eq 1 ]; then
    OLD_DB_CONTAINER="${pgs[0]}"
  elif container_exists kmila-postgres-db; then
    OLD_DB_CONTAINER=kmila-postgres-db
  else
    die "No sé cuál es la base de datos vieja (${#pgs[@]} contenedores Postgres en marcha: ${pgs[*]:-ninguno}).
     Indícalo:  OLD_DB_CONTAINER=<nombre> bash $0"
  fi
fi
container_exists "$OLD_DB_CONTAINER" || die "No existe el contenedor $OLD_DB_CONTAINER"
[ "$(docker inspect -f '{{.State.Running}}' "$OLD_DB_CONTAINER")" = true ] || die "$OLD_DB_CONTAINER no está en marcha."
OLD_DB_USER="${OLD_DB_USER:-$(docker exec "$OLD_DB_CONTAINER" sh -c 'echo "${POSTGRES_USER:-postgres}"')}"
OLD_DB_NAME="${OLD_DB_NAME:-$(docker exec "$OLD_DB_CONTAINER" sh -c 'echo "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"')}"
old_psql "SELECT 1" >/dev/null 2>&1 || die "No puedo conectar a $OLD_DB_NAME como $OLD_DB_USER en $OLD_DB_CONTAINER (usa OLD_DB_USER / OLD_DB_NAME)."
old_ver="$(old_psql "SHOW server_version_num")"
[ "$old_ver" -lt 170000 ] || die "La base vieja es Postgres $((old_ver / 10000)); la nueva es 16 y no puede restaurar un dump más nuevo."
OLD_COUNTS="$(old_psql "$COUNT_SQL" 2>/dev/null)" || die "La base $OLD_DB_NAME no tiene las tablas de Kmila (users_user, loan_loan...). ¿Es la base correcta?"
ok "Base vieja: $OLD_DB_CONTAINER · $OLD_DB_NAME (Postgres $((old_ver / 10000))) · usuarios/préstamos/pagos/caja: $OLD_COUNTS"

# Old app containers (stopped during the migration) and media source.
if [ -z "${OLD_APP_CONTAINERS:-}" ]; then
  OLD_APP_CONTAINERS="$(docker ps --format '{{.Names}} {{.Image}} {{.Label "com.docker.compose.project"}}' \
    | awk -v p="$PROJECT" '$2 ~ /backend-django-kmila/ && $3 != p {print $1}' | xargs)"
fi
[ -n "$OLD_APP_CONTAINERS" ] || warn "No encontré backend/worker/beat viejos en marcha (OLD_APP_CONTAINERS). Si siguen activos, el cobro de intereses se haría dos veces."
for c in $OLD_APP_CONTAINERS; do container_exists "$c" || die "No existe el contenedor $c (OLD_APP_CONTAINERS)"; done
[ -n "$OLD_APP_CONTAINERS" ] && ok "Se pararán: $OLD_APP_CONTAINERS"

OLD_BACKEND_CONTAINER="${OLD_BACKEND_CONTAINER:-}"
if [ -z "$OLD_BACKEND_CONTAINER" ]; then
  for c in backend-django-kmila $OLD_APP_CONTAINERS; do
    if container_exists "$c" && docker exec "$c" test -d /code/media 2>/dev/null; then OLD_BACKEND_CONTAINER="$c"; break; fi
  done
fi
if [ -n "$OLD_BACKEND_CONTAINER" ] && container_exists "$OLD_BACKEND_CONTAINER"; then
  media_old="$(docker exec "$OLD_BACKEND_CONTAINER" sh -c 'find /code/media -type f 2>/dev/null | wc -l' || echo '?')"
  ok "Archivos subidos (media) en $OLD_BACKEND_CONTAINER: $media_old"
else
  OLD_BACKEND_CONTAINER=""
  warn "No encontré el backend viejo con /code/media: los comprobantes no se copiarán (OLD_BACKEND_CONTAINER)."
fi

# Host port for the new proxy.
HTTP_PORT="$(env_get HTTP_PORT)"; HTTP_PORT="${HTTP_PORT:-8080}"
if ! docker compose ps -q proxy 2>/dev/null | grep -q .; then
  if (ss -ltnH 2>/dev/null || netstat -ltn 2>/dev/null) | awk '{print $4}' | grep -Eq "[:.]$HTTP_PORT\$"; then
    die "El puerto $HTTP_PORT ya está en uso en el host (¿la v2?). Cambia HTTP_PORT en .env."
  fi
fi
ok "Puerto del proxy nuevo: $(env_get HTTP_BIND):$HTTP_PORT"

# New database must be empty (or not created yet).
new_has_data=0
if docker compose ps -q db 2>/dev/null | grep -q . && wait_healthy db 5; then
  new_has_data="$(new_psql "SELECT count(*) FROM pg_tables WHERE schemaname='public'" 2>/dev/null || echo 0)"
fi
[ "$new_has_data" -eq 0 ] || die "La base nueva ya tiene $new_has_data tablas. Este script solo restaura en una base vacía.
     Si es de un intento anterior y quieres empezar de cero:  docker compose down -v"
ok "Base nueva vacía"

if $CHECK_ONLY; then
  echo; echo "${c_ok}Todo listo. Ejecuta sin --check para migrar.${c_0}"
  exit 0
fi

echo
echo "${c_b}Se va a migrar Kmila v2 → $(env_get BACKEND_IMAGE | sed 's/.*://')${c_0}"
echo "  · Se paran: ${OLD_APP_CONTAINERS:-(nada)}  (la app vieja queda sin servicio unos minutos)"
echo "  · La base vieja no se modifica; el dump queda en backups/"
$ASSUME_YES || { read -r -p "¿Continuar? [s/N] " ans; [[ "$ans" =~ ^[sSyY]$ ]] || { echo "Cancelado."; exit 0; }; }

# ---------------------------------------------------------------- 2. pull
step "2/6 Descargando imágenes (la v2 sigue funcionando)"
docker compose pull --quiet
docker compose up -d db
wait_healthy db 120 || die "La base nueva no arranca: docker compose logs db"
ok "Imágenes descargadas y base nueva en marcha"

# ---------------------------------------------------------------- rollback
OLD_STOPPED=false
rollback() {
  local code=$?
  [ "$code" -eq 0 ] && return
  echo; echo "${c_err}${c_b}La migración falló (código $code).${c_0}"
  if $OLD_STOPPED; then
    echo "  Parando la app nueva y arrancando de nuevo la v2..."
    docker compose stop proxy frontend beat worker backend >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    docker start $OLD_APP_CONTAINERS >/dev/null && echo "  ${c_ok}✔${c_0} v2 en marcha otra vez: $OLD_APP_CONTAINERS"
  fi
  echo "  La base vieja no se ha tocado. Revisa el error, y para reintentar desde cero:"
  echo "    docker compose down -v && bash $0"
}
trap rollback EXIT

# ---------------------------------------------------------------- 3. stop old + dump
step "3/6 Parando la v2 y copiando la base de datos"
if [ -n "$OLD_APP_CONTAINERS" ]; then
  # shellcheck disable=SC2086
  docker stop $OLD_APP_CONTAINERS >/dev/null
  OLD_STOPPED=true
  ok "Parados: $OLD_APP_CONTAINERS"
fi
OLD_COUNTS="$(old_psql "$COUNT_SQL")"   # final numbers, nothing writes any more

mkdir -p backups
DUMP="backups/v2-$(date +%Y%m%d-%H%M%S).dump"
docker exec "$OLD_DB_CONTAINER" pg_dump -U "$OLD_DB_USER" -Fc "$OLD_DB_NAME" > "$DUMP"
docker compose exec -T db pg_restore -l < "$DUMP" >/dev/null || die "El dump $DUMP no es válido."
ok "Dump: $DUMP ($(du -h "$DUMP" | cut -f1))"

docker compose exec -T db sh -c \
  'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-privileges --single-transaction --exit-on-error' < "$DUMP"
NEW_COUNTS="$(new_psql "$COUNT_SQL")"
[ "$NEW_COUNTS" = "$OLD_COUNTS" ] || die "Los datos no coinciden. Vieja: $OLD_COUNTS · Nueva: $NEW_COUNTS"
ok "Restaurado. Usuarios/préstamos/pagos/caja: $NEW_COUNTS (iguales)"

# ---------------------------------------------------------------- 4. start new
step "4/6 Arrancando la v2.3 (aplica las migraciones nuevas)"
docker compose up -d
wait_healthy backend 300 || die "El backend no arranca: docker compose logs backend"
wait_healthy proxy 60 || die "El proxy no arranca: docker compose logs proxy"
applied="$(docker compose logs backend 2>/dev/null | sed -n 's/.*Applying \([^ .]*\.[^ .]*\).*/\1/p' | xargs)"
ok "Migraciones aplicadas: ${applied:-ninguna}"
pending="$(docker compose exec -T backend python manage.py showmigrations --plan 2>/dev/null | grep -c '\[ \]' || true)"
[ "${pending:-0}" -eq 0 ] || die "Quedan $pending migraciones sin aplicar: docker compose exec backend python manage.py showmigrations"
ok "Todas las migraciones aplicadas"

# ---------------------------------------------------------------- 5. media
step "5/6 Copiando archivos subidos (comprobantes y fotos)"
if [ -n "$OLD_BACKEND_CONTAINER" ]; then
  MEDIA_DIR="backups/media-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$MEDIA_DIR"
  docker cp "$OLD_BACKEND_CONTAINER:/code/media/." "$MEDIA_DIR/"
  docker compose cp "$MEDIA_DIR/." backend:/code/media/
  docker compose exec -T -u root backend chown -R kmila:kmila /code/media
  media_new="$(docker compose exec -T backend sh -c 'find /code/media -type f | wc -l')"
  ok "Copiados $media_new archivos (copia también en $MEDIA_DIR)"
else
  warn "Sin backend viejo: no se copiaron archivos."
fi

# ---------------------------------------------------------------- 6. check
step "6/6 Comprobación final"
code="$(docker compose exec -T proxy wget -qSO- http://127.0.0.1/healthz 2>&1 | awk '/HTTP\//{print $2}' | tail -n1)"
[ "$code" = 200 ] && ok "Proxy responde (healthz 200)" || warn "healthz devolvió '${code:-nada}'"
docker compose ps --format '  {{.Service}}\t{{.Status}}'

trap - EXIT
cat <<EOF

${c_ok}${c_b}Migración completada.${c_0} La v2.3 corre en $(env_get HTTP_BIND):$HTTP_PORT
La v2 está parada (no borrada): ${OLD_APP_CONTAINERS:-—}. La base vieja sigue intacta.

${c_b}Último paso (manual): apuntar el nginx del host a la v2.3${c_0}

  location / {
    proxy_pass http://127.0.0.1:$HTTP_PORT;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-For \$remote_addr;
    proxy_set_header X-Forwarded-Proto \$scheme;
    client_max_body_size 20m;
  }

  sudo nginx -t && sudo systemctl reload nginx

${c_b}Para volver a la v2${c_0} (si algo va mal):
  docker compose stop && docker start $OLD_APP_CONTAINERS   # y devuelve el nginx a la v2

Cuando todo vaya bien unos días: borra los contenedores viejos y guarda $DUMP.
EOF
