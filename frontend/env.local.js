// Mounted over src/assets/env.js by docker-compose.local.yml.
// baseUrl '' = same origin: the proxy on http://localhost:8080 forwards /api to Django.
window.__env = {
  baseUrl: "",
  webhookUrl: "https://n8n.fabiocordoba.me/webhook",
};
