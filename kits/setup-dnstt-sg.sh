#!/usr/bin/env bash
# =====================================================================
# FlareVPN — DNSTT server kit for the NEW Singapore box (83.147.234.138)
#
# Additive-only installer. It adds exactly these things and touches
# nothing else on the box (gs-xray, Marzban, Caddy, the Telegram bot
# are never restarted or reconfigured):
#   * /usr/local/bin/dnstt-server   (official upstream, pinned source)
#   * /etc/dnstt/                   (keypair, generated only if absent)
#   * systemd unit "gs-dnstt"       (dnstt-server as user "dnstt")
#   * one iptables REDIRECT rule    (UDP 53 -> 5300, only if missing)
#   * ufw allow 53/udp              (only if ufw is installed+active)
#   * local user "flarefree"        (free-tier SSH account, no sudo)
#
# dnstt-server forwards decrypted streams to the box's own sshd
# (127.0.0.1:22), so the Flare app uses it as SSH-over-DNSTT.
#
# Run as root on the box, e.g.:
#   curl -sL <link> -o setup-dnstt-sg.sh
#   wc -c setup-dnstt-sg.sh
#   sudo bash setup-dnstt-sg.sh
# Safe to run detached (nohup) and safe to re-run: the keypair and
# the flarefree password are kept on re-runs.
# =====================================================================
set -euo pipefail

# ------------------------- Config (editable) -------------------------
TUNNEL_DOMAIN="${TUNNEL_DOMAIN:-t.mobileking.vip}"   # subdomain delegated to this server
DEST_ADDR="${DEST_ADDR:-127.0.0.1:22}"               # where the tunnel lands (local sshd)
LISTEN_PORT="${LISTEN_PORT:-5300}"                   # dnstt-server UDP port
DNSTT_GIT="${DNSTT_GIT:-https://www.bamsoftware.com/git/dnstt.git}"
DNSTT_REF="${DNSTT_REF:-v1.20210812.0}"              # pinned upstream tag (app client uses same ref)
CONF_DIR=/etc/dnstt
BIN_PATH=/usr/local/bin/dnstt-server
SERVICE_USER=dnstt
UNIT_NAME=gs-dnstt
SSH_USER_NAME=flarefree
SSH_HOST_PRINT="${SSH_HOST_PRINT:-83.147.234.138}"   # value printed in the result block
IPTABLES_BIN=/usr/sbin/iptables
# ---------------------------------------------------------------------

say() { printf '\n=== %s ===\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "Run as root (sudo bash setup-dnstt-sg.sh)."

say "1/8 Packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq git golang-go iptables iproute2 dnsutils ca-certificates curl >/dev/null
command -v go >/dev/null || die "Go toolchain not found after install."
go version

say "2/8 Build dnstt-server from pinned source ($DNSTT_REF)"
BUILD_DIR="$(mktemp -d /root/dnstt-build.XXXXXX)"
trap 'rm -rf "$BUILD_DIR"' EXIT
git clone --quiet "$DNSTT_GIT" "$BUILD_DIR/dnstt"
git -C "$BUILD_DIR/dnstt" checkout --quiet "$DNSTT_REF"
( cd "$BUILD_DIR/dnstt/dnstt-server" && GOFLAGS=-mod=mod CGO_ENABLED=0 go build -trimpath -o "$BUILD_DIR/dnstt-server" . )
install -m 0755 "$BUILD_DIR/dnstt-server" "$BIN_PATH"
echo "Installed: $BIN_PATH"
sha256sum "$BIN_PATH"

say "3/8 Service user + config dir"
id "$SERVICE_USER" >/dev/null 2>&1 || \
  useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
install -d -m 0750 -o "$SERVICE_USER" -g "$SERVICE_USER" "$CONF_DIR"

say "4/8 Keypair (generated only if absent — never overwritten)"
if [ -f "$CONF_DIR/server.key" ]; then
  echo "Existing private key kept ($CONF_DIR/server.key) — keypair NOT regenerated."
  [ -f "$CONF_DIR/server.pub" ] || die "server.key exists but server.pub is missing; restore server.pub — this kit never overwrites an existing key."
else
  # umask 077 is scoped to this subshell only (secret write).
  ( umask 077; cd "$CONF_DIR" && "$BIN_PATH" -gen-key -privkey-file server.key -pubkey-file server.pub )
  chown "$SERVICE_USER:$SERVICE_USER" "$CONF_DIR/server.key" "$CONF_DIR/server.pub"
  chmod 600 "$CONF_DIR/server.key"
  chmod 644 "$CONF_DIR/server.pub"
  echo "New keypair generated."
fi
PUBKEY="$(tr -d ' \n' < "$CONF_DIR/server.pub")"
[ -n "$PUBKEY" ] || die "server.pub is empty."

say "5/8 Free SSH account ($SSH_USER_NAME)"
FLAREFREE_CREATED=0
FLAREFREE_PASS=""
if id "$SSH_USER_NAME" >/dev/null 2>&1; then
  echo "User $SSH_USER_NAME already exists — password kept unchanged."
else
  useradd -m -s /bin/bash "$SSH_USER_NAME"
  FLAREFREE_CREATED=1
  FLAREFREE_PASS="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16 || true)"
  [ "${#FLAREFREE_PASS}" = "16" ] || die "Password generation failed."
  # umask 077 is scoped to this subshell only (secret write).
  ( umask 077; printf '%s:%s\n' "$SSH_USER_NAME" "$FLAREFREE_PASS" | chpasswd )
  echo "User $SSH_USER_NAME created with a fresh password (see result block)."
fi

say "6/8 Firewall: UDP 53 -> $LISTEN_PORT redirect (+ ufw if active)"
if "$IPTABLES_BIN" -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports "$LISTEN_PORT" 2>/dev/null; then
  echo "Redirect rule already present — kept."
else
  "$IPTABLES_BIN" -t nat -A PREROUTING -p udp --dport 53 -j REDIRECT --to-ports "$LISTEN_PORT"
  echo "Redirect rule added."
fi
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow 53/udp >/dev/null || true
  echo "ufw is active: allowed 53/udp."
else
  echo "ufw not active — skipped."
fi

say "7/8 systemd unit ($UNIT_NAME)"
cat > "/etc/systemd/system/$UNIT_NAME.service" <<UNIT_EOF
[Unit]
Description=dnstt-server (FlareVPN DNS tunnel, SG box)
After=network.target
Wants=network.target

[Service]
Type=simple
User=$SERVICE_USER
# Re-apply the UDP 53 -> $LISTEN_PORT redirect at every start (boot-safe),
# check-or-add in one shell line so it is never duplicated. '+' = root.
ExecStartPre=+/bin/sh -c '$IPTABLES_BIN -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports $LISTEN_PORT 2>/dev/null || $IPTABLES_BIN -t nat -A PREROUTING -p udp --dport 53 -j REDIRECT --to-ports $LISTEN_PORT'
ExecStart=$BIN_PATH -udp :$LISTEN_PORT -privkey-file $CONF_DIR/server.key $TUNNEL_DOMAIN $DEST_ADDR
Restart=always
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
UNIT_EOF
systemctl daemon-reload
systemctl enable "$UNIT_NAME.service" >/dev/null 2>&1 || true
systemctl restart "$UNIT_NAME.service"
sleep 2
if ! systemctl is-active --quiet "$UNIT_NAME.service"; then
  journalctl -u "$UNIT_NAME.service" -n 30 --no-pager || true
  die "gs-dnstt failed to start (log above)."
fi
echo "Service $UNIT_NAME: active"

say "8/8 Self-test (box-local checks only)"
if systemctl is-active --quiet "$UNIT_NAME.service"; then
  echo "PASS: systemd unit $UNIT_NAME is active"
else
  echo "FAIL: systemd unit $UNIT_NAME is not active"
fi
if ss -lunp 2>/dev/null | grep -q ":$LISTEN_PORT"; then
  echo "PASS: UDP $LISTEN_PORT is listening (ss -lunp)"
else
  echo "FAIL: no UDP $LISTEN_PORT listener in ss -lunp output"
fi
if "$IPTABLES_BIN" -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports "$LISTEN_PORT" 2>/dev/null; then
  echo "PASS: iptables REDIRECT udp/53 -> $LISTEN_PORT is present"
else
  echo "FAIL: iptables REDIRECT udp/53 -> $LISTEN_PORT is missing"
fi
if [ -f "$CONF_DIR/server.key" ] && [ -f "$CONF_DIR/server.pub" ]; then
  echo "PASS: key files exist ($CONF_DIR/server.key, $CONF_DIR/server.pub)"
else
  echo "FAIL: key files missing in $CONF_DIR"
fi
# dnstt-server answers NXDOMAIN to names it is not authoritative for,
# so any DNS response via 127.0.0.1#53 proves port 53 reaches it.
if command -v dig >/dev/null 2>&1; then
  if dig @127.0.0.1 smoke-test.invalid A +time=3 +tries=1 2>/dev/null | grep -q "status:"; then
    echo "PASS: UDP 53 on this box answers DNS queries (redirect works end-to-end on-box)"
  else
    echo "FAIL: no DNS answer on 127.0.0.1#53 — check the redirect rule and UDP 53 ownership"
  fi
fi
# Password-auth usability of the free account (check only — the kit
# never edits sshd configuration).
if command -v sshd >/dev/null 2>&1 && sshd -T 2>/dev/null | grep -qi '^passwordauthentication yes'; then
  echo "PASS: sshd has password authentication enabled"
else
  echo "WARN: could not confirm sshd PasswordAuthentication=yes — if it is off, $SSH_USER_NAME cannot log in with a password until it is enabled in sshd config"
fi
echo
echo "NOTE: these checks are box-local. They do NOT prove tunnel traffic"
echo "works — that still needs the Cloudflare delegation (below) and a"
echo "phone test."

cat <<RESULT_EOF

================ DNSTT SG KIT RESULT ================
DOMAIN=$TUNNEL_DOMAIN
PUBKEY=$PUBKEY
SSH_HOST=$SSH_HOST_PRINT
SSH_USER=$SSH_USER_NAME
RESULT_EOF
if [ "$FLAREFREE_CREATED" = "1" ]; then
  printf 'SSH_PASS=%s\n' "$FLAREFREE_PASS"
else
  printf 'SSH_PASS=(unchanged — the one from the first run)\n'
fi
cat <<'TAIL_EOF'
=====================================================
Screenshot the block above and send it back.

Still needed outside this box (Cloudflare DNS for mobileking.vip):
  * A record:  ns  ->  83.147.234.138   (point it at THIS box)
  * NS record: t   ->  ns.mobileking.vip (already exists — the A
    record change above is what moves the tunnel to this box)

Status anytime:  systemctl status gs-dnstt
Logs:            journalctl -u gs-dnstt -f
Pubkey again:    cat /etc/dnstt/server.pub
TAIL_EOF
