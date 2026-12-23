#!/bin/bash
# Writes a Firebase service account with a throwaway key whose token URL is a closed local port, so a server using
# it queues device sends but nothing reaches Google.
# Usage: fake-firebase-key.sh <output json>
set -euo pipefail

key=$(openssl genrsa 2048 2>/dev/null)
KEY="$key" python3 - "$1" <<'EOF'
import json, os, sys
json.dump({
    "type": "service_account",
    "project_id": "ntfy-integration-fake",
    "private_key_id": "0",
    "private_key": os.environ["KEY"],
    "client_email": "integration@ntfy-integration-fake.iam.gserviceaccount.com",
    "client_id": "0",
    "token_uri": "http://127.0.0.1:9/token",
    "auth_uri": "http://127.0.0.1:9/auth",
}, open(sys.argv[1], "w"))
EOF
