"""Generate private build settings without logging either Telegram credential."""
import json
import os
from pathlib import Path
import re
import sys

api_id = os.environ.get("API_ID", "").strip()
api_hash = os.environ.get("API_HASH", "").strip()
if not re.fullmatch(r"[1-9][0-9]{0,9}", api_id) or int(api_id) >= 2**31:
    sys.exit("API_ID must be the numeric Telegram app ID.")
if not re.fullmatch(r"[0-9a-fA-F]{32}", api_hash):
    sys.exit("API_HASH must be the 32 hexadecimal characters from my.telegram.org.")
if len(sys.argv) > 1:
    path = Path(sys.argv[1])
    cfg = {
        "api_id": api_id, "api_hash": api_hash,
        "bundle_id": "com.example.AvaGram", "team_id": "AVAGRAM000",
        "is_internal_build": "false", "is_appstore_build": "false",
        "appstore_id": "0", "app_specific_url_scheme": "avagram", "premium_iap_product_id": "",
        "enable_siri": False, "enable_icloud": False
    }
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "w") as stream:
        json.dump(cfg, stream)
print("Telegram API_ID and API_HASH are present and well formed.")
