#!/bin/sh
set -e
cd "$(dirname "$0")"
[ -f .env ] || {
  printf 'ICECAST_URL=%s\nICECAST_ADMIN_USER=%s\nICECAST_ADMIN_PASSWORD=%s\nGRAFANA_ADMIN_PASSWORD=%s\n' \
    "${1:?usage: ./install.sh http://icecast:8000 [admin_user] [admin_password]}" "${2:-admin}" "${3:-}" "$(head -c 24 /dev/urandom | base64 | tr -d '/+=')" > .env
  chmod 600 .env
}
docker compose up -d --build
echo "Grafana: http://127.0.0.1:3000  login admin / mot de passe dans .env (GRAFANA_ADMIN_PASSWORD)"
