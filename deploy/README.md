# Kmila — despliegue en el servidor (solo imágenes)

Esta carpeta es **todo** lo que necesita el servidor. No hace falta el código ni compilar nada: las imágenes se descargan de Docker Hub.

```
deploy/
├── docker-compose.yml   # db, redis, backend, worker, beat, frontend, proxy (+ flower opcional)
├── .env.example         # copiar a .env y rellenar
├── proxy/nginx.conf     # nginx de entrada: / → Angular, /api /admin /docs /static → Django, /media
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
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    client_max_body_size 20m;
  }
}
```

`API_BASE_URL` vacío hace que el frontend llame a `/api` en su propio dominio.
Si prefieres mantener `https://backend.camilacorrea.me`, ponlo en `API_BASE_URL`. Ese dominio también debe apuntar a este proxy.

## Migrar desde el despliegue actual

La imagen `backend-django-kmila-v2.2` trae el historial de migraciones de producción. Al arrancar sobre tus datos, solo aplica `loan.0004`, que añade las columnas `last_interest_accrual` y `observation`.

1. Haz un dump de la base vieja. Si es un contenedor, usa `docker exec <contenedor-postgres> pg_dump -U <usuario> -Fc <base> > backups/old.dump`. Si es una base externa, usa `pg_dump -h <host> -U <usuario> -Fc <base> > backups/old.dump`.
2. Restaura el dump en la base nueva **antes** de arrancar el backend, y después arranca todo:
   ```bash
   docker compose up -d db
   docker compose exec db pg_restore -U kmila -d kmila --no-owner --clean --if-exists /backups/old.dump
   docker compose up -d
   docker compose logs backend | grep Applying     # debe mostrar solo loan.0004
   ```
3. Copia los archivos subidos (media) del contenedor viejo:
   ```bash
   docker cp backend-django-kmila:/code/media/. /tmp/kmila-media/
   docker compose cp /tmp/kmila-media/. backend:/code/media/
   ```
4. Cambia el nginx del host para que apunte al nuevo proxy. Cuando todo funcione, para el despliegue viejo.

## Actualizar a una versión nueva

Cambia las etiquetas en `.env` (por ejemplo `-v2.3`) y ejecuta:

```bash
docker compose pull && docker compose up -d
```

Para volver atrás, vuelve a poner la etiqueta anterior y repite el comando.

## Comandos útiles

```bash
docker compose exec backend python manage.py createsuperuser
docker compose exec backend python manage.py shell
sh scripts/backup.sh                                   # backup manual
docker compose --profile monitoring up -d flower       # panel Celery en 127.0.0.1:5555
docker compose down                                    # parar (los datos se conservan)
```
