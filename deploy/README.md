# Kmila — despliegue en el servidor (solo imágenes)

Esta carpeta es **todo** lo que necesita el servidor. No hace falta el código ni compilar nada: las imágenes se descargan de Docker Hub.

```
deploy/
├── docker-compose.yml   # db, redis, backend, worker, beat, frontend, proxy (+ flower opcional)
├── .env.example         # copiar a .env y rellenar
├── proxy/default.conf.template  # nginx de entrada: / → Angular, /api /admin /docs /static → Django
└── scripts/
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

## Migrar desde el despliegue actual

La imagen `backend-django-kmila-v2.3` trae el historial de migraciones de producción. Al arrancar sobre tus datos solo aplica `loan.0004` (columnas `last_interest_accrual` y `observation`), `payment.0009` y `users.0003` (nombres aleatorios para los archivos nuevos, sin tocar los existentes).

1. Haz un dump de la base vieja. Si es un contenedor, usa `docker exec <contenedor-postgres> pg_dump -U <usuario> -Fc <base> > backups/old.dump`. Si es una base externa, usa `pg_dump -h <host> -U <usuario> -Fc <base> > backups/old.dump`.
2. Restaura el dump en la base nueva **antes** de arrancar el backend, y después arranca todo:
   ```bash
   docker compose up -d db
   docker compose exec db pg_restore -U kmila -d kmila --no-owner --clean --if-exists /backups/old.dump
   docker compose up -d
   docker compose logs backend | grep Applying     # loan.0004, payment.0009, users.0003
   ```
3. Copia los archivos subidos (media) del contenedor viejo:
   ```bash
   docker cp backend-django-kmila:/code/media/. /tmp/kmila-media/
   docker compose cp /tmp/kmila-media/. backend:/code/media/
   ```
4. Cambia el nginx del host para que apunte al nuevo proxy. Cuando todo funcione, para el despliegue viejo.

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
