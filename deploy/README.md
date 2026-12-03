# Kmila — despliegue en el servidor (solo imágenes)

Esta carpeta es **todo** lo que necesita el servidor. No hace falta el código ni compilar nada: las imágenes se descargan de Docker Hub.

```
deploy/
├── docker-compose.yml   # db, redis, backend, worker, beat, frontend, proxy (+ flower opcional)
├── .env.example         # copiar a .env y rellenar
├── proxy/default.conf.template  # nginx de entrada: / → Angular, /api /admin /docs /static → Django
└── scripts/
    ├── migrate-from-v2.sh     # migración automática desde el despliegue v2
    ├── backup.sh              # dump de la base en ./backups
    └── export-migrations.sh   # diagnóstico: exporta las migraciones de un contenedor
```

Requisitos en el servidor: Docker con el plugin `docker compose` v2.
Si el repo de Docker Hub es privado, antes ejecuta `docker login`.

## 1. Copiar la carpeta al servidor

Desde tu PC:

```powershell
scp -r D:\BACKEND\kmila-platform\docker\deploy usuario@servidor:/opt/kmila
```

## 2. Configurar

```bash
cd /opt/kmila
cp .env.example .env
nano .env
```

Rellena como mínimo `POSTGRES_PASSWORD`, `SECRET_KEY`, `ALLOWED_HOSTS`, `CSRF_TRUSTED_ORIGINS`, `CORS_ALLOWED_ORIGINS` y el correo.
**Usa una contraseña de base de datos y una `SECRET_KEY` nuevas**: las anteriores quedaron en el historial público de git.
El bloque *Security* ya viene listo para producción (`BEHIND_TLS_PROXY=true`, HSTS, registro público cerrado, sesión de 1 día).

```bash
openssl rand -base64 32                                   # POSTGRES_PASSWORD
python3 -c "import secrets; print(secrets.token_urlsafe(50))"   # SECRET_KEY
```

## 3. Arrancar

```bash
docker compose pull
docker compose up -d
docker compose ps          # todo "healthy" / "Up"
docker compose logs -f backend
```

El `backend` aplica las migraciones y ejecuta `collectstatic` al arrancar. El `worker` y el `beat` esperan a que termine.

## 4. HTTPS

El proxy escucha en `127.0.0.1:8080`, según `HTTP_BIND` y `HTTP_PORT`. En el nginx del host apunta tus dominios ahí, con TLS:

```nginx
server {
  server_name kmila.camilacorrea.me backend.camilacorrea.me;
  listen 443 ssl;   # certificados de certbot
  location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $remote_addr;
    proxy_set_header X-Forwarded-Proto $scheme;
    client_max_body_size 20m;
  }
}
```

Las cabeceras `X-Forwarded-Proto` y `X-Forwarded-For` son obligatorias. Con ellas Django sabe que va por HTTPS (cookie segura, HSTS) y el rate limit ve la IP real del cliente.

`API_BASE_URL` vacío hace que el frontend llame a `/api` en su propio dominio.
Si prefieres mantener `https://backend.camilacorrea.me`, ponlo en `API_BASE_URL` y añádelo a `CSP_EXTRA_SRC`. Ese dominio también debe apuntar a este proxy.

## Cambios de seguridad (v2.3)

- **Sesión**: el login devuelve solo el token de acceso (15 min, en memoria). La sesión se renueva con una cookie httpOnly `kmila_refresh`, así que al cerrar sesión ya no se puede reutilizar.
- **Registro público** desactivado (`ALLOW_PUBLIC_REGISTRATION=False`).
- **Archivos subidos**: `/media` ya no es público. La API entrega URLs firmadas `/api/media/<token>/` que caducan en 1 h. Los archivos existentes siguen funcionando.
- **Fuerza bruta**: 5 intentos de login por minuto por IP (Django) más `limit_req` en el proxy.
- **Flower** no arranca sin `FLOWER_PASSWORD`.
- `proxy/nginx.conf` ya no se usa: lo sustituye `proxy/default.conf.template`. Puedes borrarlo.

## Migrar desde el despliegue actual (v2)

El script `scripts/migrate-from-v2.sh` hace toda la migración. Con el `.env` ya relleno:

```bash
cd /opt/kmila
bash scripts/migrate-from-v2.sh --check   # solo comprueba, no cambia nada
bash scripts/migrate-from-v2.sh           # migra (pide confirmación)
```

Qué hace:

1. **Comprueba todo antes de parar nada**: `.env`, el puerto, la base vieja (la detecta sola), la versión de Postgres, que la base nueva esté vacía y que no vaya a pisar otro proyecto compose.
2. Descarga las imágenes mientras la v2 sigue funcionando.
3. Para el backend, el worker y el beat de la v2 (su base sigue encendida y **no se modifica**). Si las dos versiones corrieran a la vez, los intereses se cobrarían dos veces.
4. Hace un dump de la base vieja en `backups/` y lo restaura en la nueva. Compara el número de usuarios, préstamos, pagos y movimientos de caja.
5. Arranca la v2.3, que aplica solo `loan.0004`, `payment.0009` y `users.0003`.
6. Copia los comprobantes y fotos (también quedan en `backups/media-*`).

**Si algo falla** después de parar la v2, el script para la app nueva y vuelve a arrancar la v2 automáticamente.

Al terminar te muestra el cambio para el nginx del host (paso manual) y cómo volver a la v2.

Si no detecta bien el despliegue viejo, indícalo:

```bash
OLD_DB_CONTAINER=kmila-postgres-db OLD_DB_USER=db_user OLD_DB_NAME=kmila-backend-db OLD_APP_CONTAINERS="backend-django-kmila celery-worker celery-beat" bash scripts/migrate-from-v2.sh --check
```

Si dice que el proyecto `kmila` ya existe (el despliegue viejo usa ese nombre), usa otro: `COMPOSE_PROJECT_NAME=kmila23 bash scripts/migrate-from-v2.sh`, y añade `COMPOSE_PROJECT_NAME=kmila23` al `.env` para los siguientes comandos.

## Actualizar a una versión nueva

Cambia las etiquetas en `.env` (por ejemplo `-v2.4`) y ejecuta:

```bash
docker compose pull && docker compose up -d
```

Para volver atrás, vuelve a poner la etiqueta anterior y repite el comando.

## Comandos útiles

```bash
docker compose exec backend python manage.py createsuperuser
docker compose exec backend python manage.py shell
sh scripts/backup.sh                                   # backup manual
docker compose --profile monitoring up -d flower       # panel Celery en 127.0.0.1:5555 (requiere FLOWER_PASSWORD)
docker compose down                                    # parar (los datos se conservan)
```
