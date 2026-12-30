#!/bin/sh
# Generate nginx.conf from template using the container DNS nameserver as resolver.
set -e

RESOLVER=$(awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf)
if [ -z "$RESOLVER" ]; then
    echo "lb: no nameserver found in /etc/resolv.conf" >&2
    exit 1
fi
export NGINX_RESOLVER="$RESOLVER"
envsubst '${NGINX_RESOLVER}' < /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf
echo "lb: generated nginx.conf with resolver $RESOLVER"
