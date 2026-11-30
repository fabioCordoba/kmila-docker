# Angular SPA served by nginx.
# Build context: ../kmila-app (see docker-compose.yml).

# --- Build ---
FROM node:20-alpine AS build
WORKDIR /app

COPY package*.json ./
RUN npm ci --no-audit --no-fund

COPY . .
RUN npx ng build --configuration production

# --- Serve ---
FROM nginx:1.27-alpine

COPY --from=infra frontend/nginx.conf /etc/nginx/conf.d/default.conf
# Scripts in /docker-entrypoint.d/ run before nginx starts.
COPY --from=infra frontend/40-env-js.sh /docker-entrypoint.d/40-env-js.sh
RUN sed -i 's/\r$//' /docker-entrypoint.d/40-env-js.sh \
    && chmod +x /docker-entrypoint.d/40-env-js.sh

COPY --from=build /app/dist/kmila-app /usr/share/nginx/html

EXPOSE 80
