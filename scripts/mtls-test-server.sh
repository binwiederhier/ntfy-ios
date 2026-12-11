#!/usr/bin/env bash
# Runs a local ntfy server behind a TLS proxy that requires a client certificate, for trying the
# app's custom headers and client certificate settings by hand, in the simulator or on a phone.
#
#   scripts/mtls-test-server.sh start [--host NAME]... [--port 8443] [--simulator booted|UDID]
#   scripts/mtls-test-server.sh stop
#
# start generates a test CA, a server certificate and a client certificate (once; delete
# .mtls-test-server/ to start over), then runs ntfy and Caddy in Docker. Caddy refuses any
# connection without a client certificate from the test CA and requires the header
# "X-Test-Token: ntfy-test" on every request, so both settings are exercised at once.
# --host adds a name or IP to the server certificate, e.g. your Mac's name.local for a phone on the
# same network. --simulator adds the test CA to that simulator's trusted roots and puts client.p12
# in its Files app (On My iPhone), since iOS turns a .p12 that arrives by Safari, AirDrop or
# drag and drop into a configuration profile, which apps cannot use. It also puts the same file
# there as client.ntfyp12: iOS never offers a .p12 to other apps from Files, so that copy is the
# one that opens in ntfy with a tap or Share.
#
# Requests to /action-test/ need the certificate but not the header, and answer 200: HTTP action
# buttons get the target server's certificate but not its custom headers (as on Android), so an
# action pointed there shows that rule without a confusing 403.
#
# Needs Docker and openssl. Nothing here is meant for anything but local testing.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
dir="$repo/.mtls-test-server"
network="ntfy-mtls-test"
password="ntfy-test"
header_name="X-Test-Token"
header_value="ntfy-test"

command="${1:-}"
shift || true
hosts=(localhost 127.0.0.1)
port=8443
simulator=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --host) hosts+=("$2"); shift 2 ;;
        --port) port="$2"; shift 2 ;;
        --simulator) simulator="$2"; shift 2 ;;
        *) echo "Unknown option $1" >&2; exit 2 ;;
    esac
done

stop() {
    docker rm -f ntfy-mtls-test-ntfy ntfy-mtls-test-proxy >/dev/null 2>&1 || true
    docker network rm "$network" >/dev/null 2>&1 || true
}

# EC keys, -extfile and an explicit -sha256 work with both OpenSSL and the LibreSSL that macOS
# ships, which would otherwise sign with SHA-1.
generate() {
    mkdir -p "$dir"
    cd "$dir"
    local san=""
    for host in "${hosts[@]}"; do
        if [[ "$host" =~ ^[0-9.]+$ || "$host" == *:* ]]; then
            san+="IP:$host,"
        else
            san+="DNS:$host,"
        fi
    done
    openssl ecparam -genkey -name prime256v1 -out ca.key 2>/dev/null
    openssl req -new -sha256 -key ca.key -subj "/CN=ntfy local test CA" -out ca.csr
    # Explicit, because LibreSSL's req -x509 leaves out CA:TRUE and Caddy then rejects the client.
    printf "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n" > ca.ext
    openssl x509 -req -sha256 -in ca.csr -signkey ca.key -days 825 -extfile ca.ext -out ca.crt 2>/dev/null
    openssl ecparam -genkey -name prime256v1 -out server.key 2>/dev/null
    openssl req -new -sha256 -key server.key -subj "/CN=${hosts[0]}" -out server.csr
    printf "subjectAltName=%s\nextendedKeyUsage=serverAuth\n" "${san%,}" > server.ext
    # 825 days is the longest validity iOS accepts for a server certificate.
    openssl x509 -req -sha256 -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -extfile server.ext -out server.crt 2>/dev/null
    openssl ecparam -genkey -name prime256v1 -out client.key 2>/dev/null
    openssl req -new -sha256 -key client.key -subj "/CN=ntfy test client" -out client.csr
    printf "extendedKeyUsage=clientAuth\n" > client.ext
    openssl x509 -req -sha256 -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -extfile client.ext -out client.crt 2>/dev/null
    openssl pkcs12 -export -inkey client.key -in client.crt -certfile ca.crt -name "ntfy test client" \
        -passout "pass:$password" -out client.p12
    rm -f ./*.csr ./*.ext ./*.srl
    cd - >/dev/null
}

# The Files app keeps "On My iPhone" in the app group container of its local storage provider.
copy_to_simulator_files() {
    local groups metadata
    groups="$(xcrun simctl get_app_container "$simulator" com.apple.DocumentsApp groups 2>/dev/null || true)"
    local container=""
    if [[ -n "$groups" ]]; then
        container="$(awk '$1 == "group.com.apple.FileProvider.LocalStorage" { print $2 }' <<< "$groups")"
    fi
    if [[ -z "$container" ]]; then
        for metadata in "$HOME/Library/Developer/CoreSimulator/Devices/$(simulator_udid)/data/Containers/Shared/AppGroup/"*/.com.apple.mobile_container_manager.metadata.plist; do
            if [[ "$(plutil -extract MCMMetadataIdentifier raw "$metadata" 2>/dev/null)" == "group.com.apple.FileProvider.LocalStorage" ]]; then
                container="$(dirname "$metadata")"
            fi
        done
    fi
    if [[ -z "$container" ]]; then
        echo "Could not find the simulator's Files storage; copy $dir/client.p12 to the device another way," \
            "and as client.ntfyp12 to open it in ntfy from Files" >&2
        return
    fi
    mkdir -p "$container/File Provider Storage"
    cp "$dir/client.p12" "$container/File Provider Storage/"
    cp "$dir/client.p12" "$container/File Provider Storage/client.ntfyp12"
}

simulator_udid() {
    if [[ "$simulator" == "booted" ]]; then
        xcrun simctl list devices booted | sed -nE 's/.*\(([0-9A-F-]{36})\) \(Booted\).*/\1/p' | head -1
    else
        echo "$simulator"
    fi
}

start() {
    if [[ ! -f "$dir/client.p12" ]]; then
        generate
    fi
    cat > "$dir/Caddyfile" <<EOF
{
	auto_https off
}
https://:443 {
	tls /certs/server.crt /certs/server.key {
		client_auth {
			mode require_and_verify
			trust_pool file /certs/ca.crt
		}
	}
	log
	handle /action-test/* {
		respond "Action received" 200
	}
	@token header $header_name "$header_value"
	handle @token {
		reverse_proxy ntfy:80
	}
	respond "Missing or wrong $header_name header" 403
}
EOF
    stop
    docker network create "$network" >/dev/null
    docker run -d --name ntfy-mtls-test-ntfy --network "$network" --network-alias ntfy \
        -e NTFY_BASE_URL="https://${hosts[0]}:$port" -e NTFY_LISTEN_HTTP=":80" -e NTFY_BEHIND_PROXY=true \
        -e NTFY_ATTACHMENT_CACHE_DIR=/var/cache/ntfy/attachments \
        binwiederhier/ntfy serve >/dev/null
    docker run -d --name ntfy-mtls-test-proxy --network "$network" -p "$port:443" \
        -v "$dir/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$dir:/certs:ro" \
        caddy:2 >/dev/null
    if [[ -n "$simulator" ]]; then
        xcrun simctl keychain "$simulator" add-root-cert "$dir/ca.crt"
        copy_to_simulator_files
    fi

    cat <<EOF
ntfy is at https://${hosts[0]}:$port, behind a proxy that requires a client certificate and the header
"$header_name: $header_value".

  Test CA:            $dir/ca.crt  (trust it on the device: see docs/dev/testing.md)
  Client certificate: $dir/client.p12  (password: $password)
                      renamed to client.ntfyp12, it opens in ntfy from Files (--simulator copies both)

  Check from this Mac:
    curl --cacert "$dir/ca.crt" --cert "$dir/client.crt" --key "$dir/client.key" \\
      -H "$header_name: $header_value" https://localhost:$port/v1/health
  Proxy log, one line per request with the client certificate it got:
    docker logs -f ntfy-mtls-test-proxy

Stop with: scripts/mtls-test-server.sh stop
EOF
}

case "$command" in
    start) start ;;
    stop) stop; echo "Stopped" ;;
    *) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
