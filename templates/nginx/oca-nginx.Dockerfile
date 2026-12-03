# Lives in oca_wl/client/. Build context = client/.
# The nginx runtime config comes from the ConfigMap oca-wl-nginx-conf in the
# GitOps repo; this image only carries the built SPA (client/dist).
# Security: apk upgrade refreshes nginx (nginx.org alpine repo) + alpine base
# packages (zlib/openssl) — the stock image tag ships stale builds flagged by
# Trivy (NGINX2Root family). Rebuild on every release keeps them current.
FROM nginxinc/nginx-unprivileged:1.31.7-alpine
USER root
RUN apk upgrade --no-cache
USER nginx
COPY dist /usr/share/nginx/html
