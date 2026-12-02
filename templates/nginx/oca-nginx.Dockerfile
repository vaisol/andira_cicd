# Copy to oca_wl/Dockerfile.nginx (one-time). Build context = client/.
# The nginx runtime config comes from the ConfigMap oca-wl-nginx-conf in the
# GitOps repo; this image only carries the built SPA (client/dist).
FROM nginxinc/nginx-unprivileged:1.28-alpine
COPY dist /usr/share/nginx/html
