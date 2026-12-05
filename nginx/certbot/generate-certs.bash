#!/bin/bash
set -e

certbot certonly --standalone --email "$DOMAIN_EMAIL" -d "$DOMAIN_URL" --force-renewal --key-type rsa --agree-tos -v

rm -rf /etc/nginx/cert.pem
rm -rf /etc/nginx/key.pem

cp /etc/letsencrypt/live/"$DOMAIN_URL"/fullchain.pem /etc/nginx/certs/"$DOMAIN_URL"/custom.crt
cp /etc/letsencrypt/live/"$DOMAIN_URL"/privkey.pem /etc/nginx/certs/"$DOMAIN_URL"/custom.key
