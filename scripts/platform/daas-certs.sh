#!/usr/bin/env bash
# Re-issue the nginx TLS cert from a local CA.
#
# Why a CA and not another self-signed leaf: the browser scopes a manual
# "Advanced -> unsafe" exception to ONE origin, and never offers it at all for
# fetch/XHR. The frontend on front1.cluster.local:8443 calls two *other*
# origins (cluster.daas-design.de, backend.application.daas-design.de), so
# those calls die with ERR_CERT_AUTHORITY_INVALID no matter how much you click.
# One trusted CA covers all three at once.
#
# Run as root (sudo): it writes to /etc/nginx/ssl and the system trust store.
#   sudo LAN_IP=192.168.2.100 ./daas-certs.sh

# -e: abort on the first failing command. -u: abort on an unset variable.
# -o pipefail: a pipeline fails if any stage fails, not only the last one.
set -euo pipefail

# Where nginx reads its cert and key from (ssl_certificate in the vhosts).
: "${LAN_IP:?Set LAN_IP=<host-ipv4> (e.g. 192.168.2.100)}"
[[ $LAN_IP =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid IPv4 address LAN_IP=$LAN_IP" >&2; exit 1; }
SSL=${SSL:-/etc/nginx/ssl}
# Subdirectory holding the CA and the intermediate files of each re-issue.
CA=$SSL/ca
LEAF_DAYS=397   # Chrome hard-rejects leaf certs >398 days (ERR_CERT_VALIDITY_TOO_LONG)
# The CA itself may live longer: browsers do not cap a root's validity.
CA_DAYS=3650

# -p: create parent directories as needed, and do not fail if it already exists.
mkdir -p "$CA"

# ---- 1. The CA (created once, reused on every re-issue) ---------------------
# Only generate a CA if there is no CA key yet. Re-creating it would invalidate
# the copy already imported into the Windows trust store.
if [[ ! -f $CA/daas-ca.key ]]; then
    # openssl req -x509: produce a self-signed certificate directly (no CSR).
    #   -newkey rsa:4096  generate a fresh 4096-bit RSA key at the same time
    #   -nodes            do not encrypt the key ("no DES"), so no passphrase
    #   -sha256           sign with SHA-256
    #   -keyout / -out    where to write the private key / the certificate
    #   -subj             set the subject non-interactively instead of prompting
    #   basicConstraints  CA:TRUE marks it as a CA; pathlen:0 allows it to sign
    #                     leaf certs only, not further intermediate CAs
    #   keyUsage          restrict the key to signing certs and revocation lists
    #   2>/dev/null       hide openssl's progress output
    openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days "$CA_DAYS" \
        -keyout "$CA/daas-ca.key" -out "$CA/daas-ca.crt" \
        -subj "/C=DE/ST=HE/L=FFM/O=DESIGN DaaS/CN=DESIGN DaaS Lab CA" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
    # 600 = read/write for the owner only. Whoever holds this key can mint a
    # cert for any name that every machine trusting the CA will accept.
    chmod 600 "$CA/daas-ca.key"
    echo "  created CA   $CA/daas-ca.crt"
else
    echo "  reusing CA   $CA/daas-ca.crt"
fi

# ---- 2. SANs -- every name nginx answers to, across all three server blocks -
# Write an OpenSSL config file ($LAN_IP is expanded into [alt]).
# Browsers ignore the CN and only match the hostname against subjectAltName,
# so every hostname and IP a client may use must appear in [alt].
cat > "$CA/san.cnf" <<SAN
[req]
distinguished_name = dn
[dn]
[v3_leaf]
basicConstraints       = CA:FALSE
keyUsage               = critical,digitalSignature,keyEncipherment
extendedKeyUsage       = serverAuth
subjectAltName         = @alt
[alt]
DNS.1 = pve.cluster.local
DNS.2 = front0.cluster.local
DNS.3 = front1.cluster.local
DNS.4 = cluster.daas-design.de
DNS.5 = backend.application.daas-design.de
DNS.6 = pve1.daas-design.de
DNS.7 = localhost
IP.1  = $LAN_IP
IP.2  = 127.0.0.1
SAN

# ---- 3. The leaf ------------------------------------------------------------
# Generate a new 2048-bit key for the server and a certificate signing request
# (CSR) for it. Without -x509, `openssl req` writes a CSR rather than a cert.
# A new leaf key is made on every run; only the CA key is kept.
openssl req -newkey rsa:2048 -nodes -sha256 \
    -keyout "$CA/leaf.key" -out "$CA/leaf.csr" \
    -subj "/C=DE/ST=HE/L=FFM/O=DESIGN DaaS/CN=front1.cluster.local" \
    -config "$CA/san.cnf" 2>/dev/null

# Have the CA sign the CSR, producing the leaf certificate.
#   -req                  the input is a CSR
#   -CA / -CAkey          sign with this CA certificate and its key
#   -CAcreateserial       create daas-ca.srl to track serial numbers if missing
#   -extfile/-extensions  copy the [v3_leaf] section (incl. the SANs) into the
#                         cert. A CSR's extensions are NOT copied by default.
openssl x509 -req -in "$CA/leaf.csr" -sha256 -days "$LEAF_DAYS" \
    -CA "$CA/daas-ca.crt" -CAkey "$CA/daas-ca.key" -CAcreateserial \
    -extfile "$CA/san.cnf" -extensions v3_leaf \
    -out "$CA/leaf.crt" 2>/dev/null

# ---- 4. Install: leaf+CA chain so clients that lack the root still build it --
# Keep one copy of the original self-signed cert and key. -n (no-clobber) never
# overwrites, so the backup stays the first, pre-CA version across re-runs.
# `|| true` ignores the failure when there is no original to back up.
cp -n "$SSL/selfsigned.crt" "$SSL/selfsigned.crt.presigned" 2>/dev/null || true
cp -n "$SSL/selfsigned.key" "$SSL/selfsigned.key.presigned" 2>/dev/null || true
# Overwrite the files nginx already points at, so no vhost config has to
# change. The cert file holds the leaf first, then the CA: the chain order
# nginx sends to clients.
cat "$CA/leaf.crt" "$CA/daas-ca.crt" > "$SSL/selfsigned.crt"
cp "$CA/leaf.key" "$SSL/selfsigned.key"
chmod 600 "$SSL/selfsigned.key"

# ---- 5. Trust the CA on this host (curl, python, the status script) ---------
# Debian's trust store: drop the CA (must end in .crt) into this directory,
# then update-ca-certificates rebuilds /etc/ssl/certs/ca-certificates.crt,
# the bundle curl and most tools read.
cp "$CA/daas-ca.crt" /usr/local/share/ca-certificates/daas-lab-ca.crt
update-ca-certificates >/dev/null

# Test the config (including that the new cert and key match) before applying
# it. Because of `set -e`, a failing test stops the script here, and the
# running nginx keeps serving the old cert.
nginx -t
# Graceful reload: new workers get the new cert; open connections finish.
systemctl reload nginx
echo "  nginx reloaded"
