#!/bin/sh
# Writes the Angular runtime config from the container environment.
# API_BASE_URL empty = same origin (requests go through the proxy service).
# WEBHOOK_URL empty = keep the default from src/environments/environments.ts.
set -e

WEBHOOK_LINE=""
if [ -n "${WEBHOOK_URL:-}" ]; then
  WEBHOOK_LINE=",
  webhookUrl: \"${WEBHOOK_URL}\""
fi

cat > /usr/share/nginx/html/assets/env.js <<EOF
window.__env = {
  baseUrl: "${API_BASE_URL:-}"${WEBHOOK_LINE}
};
EOF

echo "env.js generado: baseUrl='${API_BASE_URL:-}'"
