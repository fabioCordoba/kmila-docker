# Kmila — Docker

Infraestructura completa de Kmila para **local** y **producción** con un solo `docker compose`.

```
kmila-platform/
├── kmila-backend/        # Django (repo)
├── kmila-app/            # Angular (repo)
└── docker/               # ← esta carpeta
    ├── docker-compose.yml        # stack base (común)
    ├── docker-compose.local.yml  # override local: DEBUG, recarga en caliente, puertos
    ├── docker-compose.prod.yml   # override prod: restart always, límites de logs
    ├── .env.local.example        # variables para local
    ├── .env.prod.example         # variables para producción
    ├── backend/   Dockerfile, entrypoint.sh
    ├── frontend/  Dockerfile, nginx.conf, 40-env-js.sh, env.local.js
    └── proxy/     nginx.conf
```

## Servicios

| Servicio   | Qué es                                   | Local                       | Producción                    |
|------------|------------------------------------------|-----------------------------|-------------------------------|
| `proxy`    | nginx de entrada: `/` → Angular, `/api`, `/admin`, `/docs`, `/static` → Django, `/media` → volumen | http://localhost:8080 | `HTTP_BIND:HTTP_PORT` (detrás de tu TLS) |
| `frontend` | Angular                                  | `ng serve` con live reload  | build de producción en nginx  |
| `backend`  | Django                                   | `runserver` (autoreload), también en http://localhost:8000 | gunicorn |
| `worker`   | Celery worker                            | ✔                           | ✔                             |
| `beat`     | Celery beat (cobro diario de intereses)  | ✔                           | ✔                             |
| `db`       | PostgreSQL 16                            | localhost:5433              | no publicado                  |
| `redis`    | Broker de Celery                         | localhost:6379              | no publicado                  |
| `flower`   | Panel de Celery (opcional, `--profile monitoring`) | localhost:5555    | 127.0.0.1:5555                |

El frontend y la API comparten dominio a través del proxy, así que no hace falta CORS.
El `backend` aplica las migraciones y ejecuta `collectstatic` al arrancar. El `worker` y el `beat` esperan a que termine.

El `.env` elige el entorno mediante `COMPOSE_FILE`, así que en ambos casos el comando es el mismo: `docker compose up -d --build`.

---

## Local

```powershell
cd D:\BACKEND\kmila-platform\docker
Copy-Item .env.local.example .env
docker compose up -d --build
```

- App: http://localhost:8080 · Swagger: http://localhost:8080/docs/ (solo para admin) · Admin: http://localhost:8080/admin/
- Los cambios en `kmila-backend` y `kmila-app` se aplican al momento, sin reconstruir la imagen.
- La primera vez, el frontend tarda unos minutos porque ejecuta `npm ci` dentro del contenedor.

Crear un administrador:

```powershell
docker compose exec backend python manage.py createsuperuser
```

> El superusuario de Django no tiene `rol="administrator"`. Si la app lo requiere, ajústalo en el admin de Django.

Comandos útiles:

```powershell
docker compose ps                          # estado
docker compose logs -f backend worker beat # logs
docker compose exec backend python manage.py shell
docker compose run --rm frontend npm ci    # tras cambiar package.json
docker compose down                        # parar (los datos se conservan)
docker compose down -v                     # parar y BORRAR la base local
```

### Migraciones en local

El repo del backend todavía no tiene migraciones. Con `AUTO_MAKEMIGRATIONS=true`, el backend las genera al arrancar dentro de `kmila-backend/apps/*/migrations/`.
**No las subas al repo todavía** (lee la sección siguiente).

---

## Producción

### ⚠️ Antes del primer despliegue: migraciones

La base de producción ya tiene un historial de migraciones que se generó dentro del contenedor viejo.
Si se generan migraciones nuevas, Django creerá que ya están aplicadas (`0001_initial`) y **no creará las columnas nuevas** (`last_interest_accrual`, `observation`).

1. Copia las migraciones reales del contenedor actual al repo:
   ```bash
   for app in users wallet loan payment; do
     docker cp backend-django-kmila:/code/apps/$app/migrations/. kmila-backend/apps/$app/migrations/
   done
   ```
2. En tu máquina, con esas migraciones copiadas, ejecuta `python manage.py makemigrations`. Eso genera solo la migración de los campos nuevos.
3. Haz commit de **todas** las migraciones en `kmila-backend` y despliega con `AUTO_MAKEMIGRATIONS=false`.

### Primer despliegue en el servidor

```bash
# Estructura igual a la de local:
#   ~/kmila-platform/{kmila-backend,kmila-app,docker}
cd ~/kmila-platform/docker
cp .env.prod.example .env
nano .env        # rellena POSTGRES_PASSWORD, SECRET_KEY, dominios, email...
docker compose up -d --build
```

### Traer los datos de la base actual

```bash
# 1. Dump desde el Postgres viejo
docker exec kmila-postgres-db pg_dump -U db_user -Fc kmila-backend-db > docker/backups/kmila.dump
# 2. Restaurar en el nuevo (con el stack parado salvo db)
docker compose up -d db
docker compose exec db pg_restore -U kmila -d kmila --no-owner --clean --if-exists /backups/kmila.dump
docker compose up -d
```

### TLS y dominios

El `proxy` escucha en `127.0.0.1:8080`. Delante debe haber un nginx o Caddy en el host que termine HTTPS.
Ese proxy tiene que enviar `X-Forwarded-Proto https`; Django lo necesita para las cookies seguras y el admin.

Ejemplo con nginx en el host:

```nginx
server {
  server_name kmila.camilacorrea.me backend.camilacorrea.me;
  listen 443 ssl;  # certificados de certbot
  location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    client_max_body_size 20m;
  }
}
```

- `API_BASE_URL=` (vacío): el frontend llama a `/api` en su propio dominio. Es la opción recomendada.
- `API_BASE_URL=https://backend.camilacorrea.me`: mantiene el dominio separado de la API. Ese dominio también debe apuntar a este proxy, y el dominio del frontend tiene que estar en `CORS_ALLOWED_ORIGINS`.

La URL de la API se lee **al arrancar el contenedor** (`assets/env.js`), así que puedes cambiarla sin recompilar Angular.

### Actualizar

```bash
cd ~/kmila-platform
git -C kmila-backend pull && git -C kmila-app pull
cd docker && docker compose up -d --build
```

Otra opción es construir las imágenes en otra máquina y subirlas a un registry. Define `BACKEND_IMAGE` y `FRONTEND_IMAGE` en `.env`, y luego:

```bash
# en tu máquina
docker compose build && docker compose push
# en el servidor
docker compose pull && docker compose up -d
```

### Backups

```bash
docker compose exec db sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB" > /backups/kmila-$(date +%F).dump'
```

Los dumps quedan en `docker/backups/`, que está en `.gitignore`.

---

## Variables

Todas están documentadas en `.env.local.example` y `.env.prod.example`. Las imprescindibles en producción son:

| Variable | Para qué |
|----------|----------|
| `POSTGRES_PASSWORD` | Contraseña de la base de datos |
| `SECRET_KEY` | Clave de Django (`python -c "import secrets; print(secrets.token_urlsafe(50))"`) |
| `ALLOWED_HOSTS`, `CSRF_TRUSTED_ORIGINS`, `CORS_ALLOWED_ORIGINS` | Dominios reales |
| `API_BASE_URL` | Vacío = mismo dominio |
| `SENDGRID_API_KEY`, `SENDGRID_FROM_EMAIL` | Correo |
