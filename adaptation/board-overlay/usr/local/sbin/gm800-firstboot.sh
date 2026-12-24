#!/bin/sh
# GM800 first-boot initialization (runs once before ssh/postgresql start).
# - Enforce hostname GM800 and matching /etc/hosts entry
# - Generate per-machine SSH host keys (removed from image for hygiene)
# - Generate snakeoil SSL key/cert required by PostgreSQL
set -u
FLAG=/var/lib/gm800-firstboot.done
[ -f "$FLAG" ] && exit 0

export DEBIAN_FRONTEND=noninteractive

echo GM800 > /etc/hostname
if [ -f /etc/hosts ]; then
    sed -i -e 's|^127\.0\.1\.1.*|127.0.1.1 GM800 fnnas|' -e 's/cx3566-z/GM800/g' /etc/hosts
    grep -q '^127\.0\.1\.1' /etc/hosts || echo '127.0.1.1 GM800 fnnas' >> /etc/hosts
else
    printf '127.0.0.1\tlocalhost\n127.0.1.1\tGM800 fnnas\n' > /etc/hosts
fi
hostname GM800 2>/dev/null || true
hostnamectl set-hostname GM800 2>/dev/null || true

if [ ! -s /etc/ssh/ssh_host_ed25519_key ] || [ ! -s /etc/ssh/ssh_host_rsa_key ]; then
    /usr/bin/ssh-keygen -A >/dev/null 2>&1 || true
fi

if [ ! -s /etc/ssl/private/ssl-cert-snakeoil.key ] || [ ! -s /etc/ssl/certs/ssl-cert-snakeoil.pem ]; then
    mkdir -p /etc/ssl/private /etc/ssl/certs
    if command -v make-ssl-cert >/dev/null 2>&1; then
        make-ssl-cert generate-default-snakeoil --force-overwrite >/dev/null 2>&1 || true
    fi
    # Fallback if make-ssl-cert was unavailable or failed
    if [ ! -s /etc/ssl/private/ssl-cert-snakeoil.key ] && command -v openssl >/dev/null 2>&1; then
        openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
            -keyout /etc/ssl/private/ssl-cert-snakeoil.key \
            -out /etc/ssl/certs/ssl-cert-snakeoil.pem \
            -subj "/CN=GM800" >/dev/null 2>&1 || true
        chown root:ssl-cert /etc/ssl/private/ssl-cert-snakeoil.key 2>/dev/null || true
        chmod 0640 /etc/ssl/private/ssl-cert-snakeoil.key 2>/dev/null || true
    fi
fi

mkdir -p "$(dirname "$FLAG")"
touch "$FLAG"
exit 0
