#!/bin/bash
set +x
set -u
set -e
set -o pipefail

fatal_error () {
  printf "FATAL ERROR: shutting down\n"
  shutdown -h now
}

trap 'fatal_error' ERR

# Remove SSH mock public key
sed -i '/.*${ssh_mock_public_key}.*/d' '${ssh_authorized_keys_file}'

# Enable the nbd module
modprobe nbd nbds_max=128
echo "nbd" > /etc/modules-load.d/nbd.conf
echo "options nbd nbds_max=128" > /etc/modprobe.d/nbd.conf

# Install requirements
apt-get update
apt-get install -o Acquire::Retries="5" -y curl

# Remove uneeded packages
apt-get remove -y libx11-6
apt-get autoremove -y

# Perform unattended upgrades
unattended-upgrade -v

DD_AUTH_MODE="${auth_mode}"
DD_WIF_AZURE_AUDIENCE="${wif_azure_audience}"
AZURE_CLIENT_ID="${azure_client_id}"

if [[ "$DD_AUTH_MODE" == "wif" ]]; then
  DD_AGENT_API_KEY="ENC[wif_intake_key]"
else
  re='@Microsoft.KeyVault\(SecretUri=(https://.*)\)'
  if [[ "${api_key}" =~ $re ]]; then
    echo "Datadog API key is a Key Vault reference"
    DD_AGENT_API_KEY="ENC[${api_key}]"
  else
    DD_AGENT_API_KEY="${api_key}"
  fi
  DD_SCANNER_API_KEY="$DD_AGENT_API_KEY"
fi

# Append the last 6 bytes of the VM UUID to prevent hostname collisions
VM_ID=$(cat /sys/devices/virtual/dmi/id/product_uuid)
DD_HOSTNAME="$(hostname)-${VM_ID:(-12)}"
DD_SITE="${site}"
DD_AGENTLESS_VERSION="${scanner_version}"
DD_AGENTLESS_CHANNEL="${scanner_channel}"

hostnamectl hostname "$DD_HOSTNAME"

# Install the agent
DD_INSTALL_ONLY=true \
  DD_API_KEY="TBD" \
  DD_SITE="$DD_SITE" \
  DD_HOSTNAME="$DD_HOSTNAME" \
  bash -c "$(curl -L https://s3.amazonaws.com/dd-agent/scripts/install_script_agent7.sh)"
usermod -a -G systemd-journal dd-agent

# Install the agentless-scanner
echo "deb [signed-by=/usr/share/keyrings/datadog-archive-keyring.gpg] https://apt.datadoghq.com/ $DD_AGENTLESS_CHANNEL agentless-scanner" >> /etc/apt/sources.list.d/datadog.list
apt-get update
agentless_pkg_pattern="([[:digit:]]:)?$DD_AGENTLESS_VERSION(\.[[:digit:]]+){0,1}(~rc\.[[:digit:]]+)?(-[[:digit:]])?"
agentless_version_custom="$(apt-cache madison datadog-agentless-scanner | grep -E "$agentless_pkg_pattern" -om1)" || true
if [ -z "$agentless_version_custom" ]; then
  printf "Could not find a version of datadog-agentless-scanner from %s" "$DD_AGENTLESS_VERSION"
  exit 1
fi
# We mask/unmask because apt auto-starts the service, and we do
# not want to start it before the configuration is in place.
systemctl mask datadog-agentless-scanner.service
apt-get install -o Acquire::Retries="5" -y "datadog-agentless-scanner=$agentless_version_custom"
systemctl unmask datadog-agentless-scanner.service

# Adding automatic reboot on kernel updates
cat << EOF >> /etc/apt/apt.conf.d/50unattended-upgrades
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "now";
EOF

# Perform unattended upgrades 10 min after boot, then every 3 hours
cat << EOF > /etc/systemd/system/apt-daily-upgrade.timer
[Unit]
Description=Daily apt upgrade and clean activities
After=apt-daily.timer

[Timer]
OnActiveSec=10min
OnCalendar=0/3:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl restart apt-daily-upgrade.timer

# Activate agentless scanner logging
mkdir -p /etc/datadog-agent/conf.d/agentless-scanner.d
cat <<EOF > /etc/datadog-agent/conf.d/agentless-scanner.d/conf.yaml
logs:
  - type: file
    path: "/var/log/datadog/agentless-scanner.log"
    service: "agentless-scanner"
    source: go
    sourcecategory: sourcecode
    start_position: beginning
EOF

chown -R dd-agent: /etc/datadog-agent/conf.d/agentless-scanner.d

# Custom configuration for agent
cat <<EOF > /etc/datadog-agent/datadog.yaml
api_key: $DD_AGENT_API_KEY
site: $DD_SITE
hostname: $DD_HOSTNAME
logs_enabled: true
ec2_prefer_imdsv2: true
tags: ["Datadog:true","DatadogAgentlessScanner:true"]
secret_backend_command: /usr/local/bin/dd-secret-backend
EOF

if [[ "$DD_AUTH_MODE" == "wif" ]]; then
  cat <<'WIFEOF' > /usr/local/bin/dd-secret-backend.py
#!/usr/bin/env python3
import json, os, sys, urllib.parse, urllib.request

class _NoRedir(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **kw):
        return None

def fetch_wif_intake_key(site, audience, client_id):
    qs = urllib.parse.urlencode({"api-version": "2018-02-01", "resource": audience, "client_id": client_id})
    mreq = urllib.request.Request(
        f"http://169.254.169.254/metadata/identity/oauth2/token?{qs}",
        headers={"Metadata": "true"},
    )
    with urllib.request.build_opener(_NoRedir()).open(mreq, timeout=10) as r:
        jwt = (json.loads(r.read() or b"{}").get("access_token") or "").strip()
    if not jwt:
        raise RuntimeError("empty JWT from Azure IMDS")
    ereq = urllib.request.Request(
        f"https://api.{site}/api/v2/intake-key",
        data=b"",
        method="POST",
        headers={
            "Authorization": f"Delegated oidc-{jwt}",
            "Accept": "application/vnd.api+json",
            "Dd-Call-Source": "azure-agentless-wif",
        },
    )
    with urllib.request.build_opener(_NoRedir()).open(ereq, timeout=15) as r:
        key = (json.loads(r.read() or b"{}").get("data", {}).get("attributes", {}).get("api_key") or "").strip()
    if not key:
        raise RuntimeError("empty api_key from Datadog WIF intake exchange")
    return key

site = os.environ["DD_SITE"]
aud = os.environ["DD_WIF_AUDIENCE"]
cid = os.environ["AZURE_CLIENT_ID"]
if "--raw" in sys.argv:
    sys.stdout.write(fetch_wif_intake_key(site, aud, cid))
    sys.exit(0)
req = json.loads(sys.stdin.read() or "{}")
out, cached = {}, None
for h in req.get("secrets", []):
    try:
        if h == "wif_intake_key":
            if cached is None:
                cached = fetch_wif_intake_key(site, aud, cid)
            out[h] = {"value": cached}
        else:
            out[h] = {"error": f"unknown handle: {h}"}
    except Exception as exc:
        out[h] = {"error": str(exc)}
sys.stdout.write(json.dumps(out))
WIFEOF
  cat <<EOF > /usr/local/bin/dd-secret-backend
#!/bin/bash
exec env DD_SITE="$DD_SITE" DD_WIF_AUDIENCE="$DD_WIF_AZURE_AUDIENCE" AZURE_CLIENT_ID="$AZURE_CLIENT_ID" /usr/local/bin/dd-secret-backend.py "\$@"
EOF
  chown dd-agent: /usr/local/bin/dd-secret-backend /usr/local/bin/dd-secret-backend.py
  chmod 700 /usr/local/bin/dd-secret-backend /usr/local/bin/dd-secret-backend.py
  DD_SCANNER_API_KEY="$(/usr/local/bin/dd-secret-backend --raw)"
else
  cat <<EOF > /usr/local/bin/dd-secret-backend
#!/bin/bash
datadog-agentless-scanner secrets || exit 1
EOF
  chown dd-agent: /usr/local/bin/dd-secret-backend
  chmod 700 /usr/local/bin/dd-secret-backend
fi

cat <<EOF > /etc/datadog-agent/agentless-scanner.yaml
hostname: $DD_HOSTNAME
api_key: $DD_SCANNER_API_KEY
site: $DD_SITE
azure_client_id: ${azure_client_id}
installation_mode: terraform
installation_version: 0.11.6
EOF

chown dd-agent: /etc/datadog-agent/agentless-scanner.yaml
chmod 600 /etc/datadog-agent/agentless-scanner.yaml

# Restart the agent
systemctl restart datadog-agent

# Stop the scanner after 24 hours. This will cause the health
# probe to fail and trigger an automatic instance replacement.
systemd-run --on-boot=24h systemctl stop datadog-agentless-scanner

# Enable and start datadog-agentless-scaner
systemctl enable --now datadog-agentless-scanner
