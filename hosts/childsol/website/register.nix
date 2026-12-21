{ config, pkgs, lib, ... }:

let
  registerPort = 8089;

  serverScript = pkgs.writeScriptBin "matrix-register-server" ''#!${pkgs.python3}/bin/python3
import os
import json
import sqlite3
import secrets
import smtplib
import ssl
import threading
import time
import urllib.request
import urllib.error
import urllib.parse
from email.message import EmailMessage
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

ABS_DB = "/var/lib/audiobookshelf/config/absdatabase.sqlite"
EMAILS_FILE = "/var/lib/continuwuity/user_recovery_emails.json"
SMTP_URI_FILE = "/var/lib/continuwuity/smtp-uri"
DOUBLE_PUPPET_SECRET_FILE = "/run/secrets/matrix_double_puppet_secret"

# The homeserver owns passwords and email addresses. The portal never touches
# the database: registration links the address as a verified third-party ID
# and resets run through continuwuity's own email flow. Sable's in-app code
# flow asks the homeserver's admin room to change the address or password
# after the portal proves the user owns the account.
MATRIX = "http://127.0.0.1:6167/_matrix/client/v3"
SERVER_NAME = "moonburst.net"
ADMIN_USER = "@moonburst:" + SERVER_NAME
ADMIN_ROOM_ALIAS = "#admins:" + SERVER_NAME
ADMIN_BOT = "@conduit:" + SERVER_NAME

RECOVERY_COOLDOWN = 60
LINK_COOLDOWN = 60
CODE_COOLDOWN = 60
RECOVERY_TTL = 3600
PENDING_TTL = 3600
CODE_TTL = 600
MAX_CODE_ATTEMPTS = 5
MAX_BODY_BYTES = 16 * 1024
MAX_PENDING = 200
EMAILS_LOCK = threading.Lock()
PENDING_LOCK = threading.Lock()
CODE_LOCK = threading.Lock()
ADMIN_COMMAND_LOCK = threading.Lock()
# Registration email verification, keyed by an opaque id handed to the page.
LINK_PENDING = {}
# Password reset sessions, keyed by username.
RESET_PENDING = {}
# Last self-service email-link request per username, for the cooldown.
LINK_REQUESTS = {}
# Email-code sessions for Sable, keyed by (purpose, username).
CODE_PENDING = {}
ADMIN_ROOM_CACHE = {"id": ""}
# Origins allowed to call the code endpoints from Sable (web and desktop).
CORS_ORIGINS = {
    "https://matrix.moonburst.net",
    "https://moonburst.net",
    "https://register.moonburst.net",
    "sable-app://app",
}

def matrix_call(path, payload, token=None, timeout=15):
    req = urllib.request.Request(
        MATRIX + path,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        body = resp.read().decode("utf-8")
        return json.loads(body) if body else {}

def matrix_request(method, path, payload=None, token=None, timeout=15):
    data_payload = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(MATRIX + path, data=data_payload, method=method)
    if payload is not None:
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        body = resp.read().decode("utf-8")
        return json.loads(body) if body else {}

def matrix_get(path, token, timeout=15):
    req = urllib.request.Request(
        MATRIX + path, headers={"Authorization": "Bearer " + token}
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        body = resp.read().decode("utf-8")
        return json.loads(body) if body else {}

def account_emails(access_token):
    # Addresses this account has already verified. Element (and anything else
    # talking to the homeserver directly) binds them without ever telling the
    # portal, so the portal adopts them instead of asking for a second round
    # trip. An unreachable or unknown response just means "nothing to adopt".
    try:
        data = matrix_get("/account/3pid", access_token)
    except Exception:
        return set()
    return {
        str(t.get("address", "")).lower()
        for t in data.get("threepids") or []
        if t.get("medium") == "email" and t.get("address")
    }

def matrix_errcode(err):
    try:
        return json.loads(err.read().decode("utf-8")).get("errcode", "")
    except Exception:
        return ""

def mask_email(address):
    local, _, domain = address.partition("@")
    return (local[:2] or local) + "****@" + domain

def matrix_login(username, password):
    # Linking an address on an existing account needs a token for that account.
    # Requiring the password here is also the only auth check the portal does.
    data = matrix_call("/login", {
        "type": "m.login.password",
        "identifier": {"type": "m.id.user", "user": username},
        "password": password,
        "initial_device_display_name": "Moon Burst portal",
    })
    token = data.get("access_token", "")
    if not token:
        raise RuntimeError("homeserver did not return an access token")
    return token

def prune_pending():
    now = time.time()
    with PENDING_LOCK:
        for table in (LINK_PENDING, RESET_PENDING):
            for key in [k for k, v in table.items() if v["expires"] < now]:
                table.pop(key, None)
        for table in (LINK_PENDING, RESET_PENDING):
            while len(table) > MAX_PENDING:
                table.pop(next(iter(table)))

def save_user_email(username, email):
    # Read-modify-write under a lock and swap the file in atomically: the
    # server is threaded, and two registrations at once must not lose an entry.
    with EMAILS_LOCK:
        data = {}
        if os.path.exists(EMAILS_FILE):
            try:
                with open(EMAILS_FILE, "r") as f: data = json.load(f)
            except Exception: data = {}
        data[username.lower()] = email
        tmp = EMAILS_FILE + ".tmp"
        try:
            with open(tmp, "w") as f:
                json.dump(data, f)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, EMAILS_FILE)
        except Exception as e:
            print("Error saving email:", e)

def get_user_email(username):
    if os.path.exists(EMAILS_FILE):
        try:
            with open(EMAILS_FILE, "r") as f: data = json.load(f)
            return data.get(username.lower())
        except Exception: pass
    return None

def delete_user_email(username):
    # Drop an entry the homeserver does not agree with. Older portal versions
    # recorded the address a user typed at registration without ever binding
    # it as a 3PID, which left resets that could never be sent.
    key = username.lower()
    with EMAILS_LOCK:
        if not os.path.exists(EMAILS_FILE): return
        try:
            with open(EMAILS_FILE, "r") as f: data = json.load(f)
        except Exception: return
        if key not in data: return
        data.pop(key, None)
        tmp = EMAILS_FILE + ".tmp"
        try:
            with open(tmp, "w") as f:
                json.dump(data, f)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, EMAILS_FILE)
        except Exception as e:
            print("Error pruning email:", e)

def start_email_link(access_token, email):
    client_secret = secrets.token_hex(16)
    data = matrix_call(
        "/account/3pid/email/requestToken",
        {"client_secret": client_secret, "email": email, "send_attempt": 1},
        token=access_token,
    )
    sid = data.get("sid", "")
    if not sid:
        raise RuntimeError("homeserver did not return a session id")
    return sid, client_secret

def request_password_reset(email):
    client_secret = secrets.token_hex(16)
    data = matrix_call(
        "/account/password/email/requestToken",
        {"client_secret": client_secret, "email": email, "send_attempt": 1},
    )
    sid = data.get("sid", "")
    if not sid:
        raise RuntimeError("homeserver did not return a session id")
    return sid, client_secret

def normalize_username(raw):
    value = str(raw or "").strip()
    if value.startswith("@"):
        value = value[1:]
    if ":" in value:
        value, _, domain = value.partition(":")
        if domain != SERVER_NAME:
            return ""
    if not value or any(c.isspace() for c in value) or value.startswith("#"):
        return ""
    return value

def admin_user_id(username):
    return "@" + username + ":" + SERVER_NAME

def admin_access_token():
    with open(DOUBLE_PUPPET_SECRET_FILE, "r") as f:
        return f.read().strip()

def admin_room_id(token):
    if ADMIN_ROOM_CACHE["id"]:
        return ADMIN_ROOM_CACHE["id"]
    path = "/directory/room/" + urllib.parse.quote(ADMIN_ROOM_ALIAS, safe="")
    data = matrix_request("GET", path)
    room_id = data.get("room_id", "")
    if not room_id:
        raise RuntimeError("admin room not found")
    ADMIN_ROOM_CACHE["id"] = room_id
    return room_id

def admin_command(command):
    # Send the command as the server admin through the double-puppet appservice,
    # then read the admin bot reply in the same admin room.
    with ADMIN_COMMAND_LOCK:
        token = admin_access_token()
        room = admin_room_id(token)
        room_q = urllib.parse.quote(room, safe="")
        user_q = urllib.parse.quote(ADMIN_USER, safe="")
        txn = secrets.token_hex(12)
        sent = matrix_request(
            "PUT",
            "/rooms/" + room_q + "/send/m.room.message/" + txn + "?user_id=" + user_q,
            {"msgtype": "m.text", "body": command},
            token=token,
        )
        sent_id = sent.get("event_id", "")
        deadline = time.time() + 10
        while time.time() < deadline:
            time.sleep(0.35)
            query = urllib.parse.urlencode({"dir": "b", "limit": "20", "user_id": ADMIN_USER})
            data = matrix_request("GET", "/rooms/" + room_q + "/messages?" + query, token=token)
            for event in data.get("chunk") or []:
                if sent_id and event.get("event_id") == sent_id:
                    break
                if event.get("sender") != ADMIN_BOT:
                    continue
                body = str((event.get("content") or {}).get("body") or "")
                if not body:
                    continue
                if "Command failed" in body:
                    raise RuntimeError(body)
                return body
        raise RuntimeError("admin command returned no reply")

def get_account_email(username):
    try:
        body = admin_command("!admin users get-email " + admin_user_id(username))
        marker = "has the associated email address "
        if marker in body:
            return body.split(marker, 1)[1].strip().rstrip(".").strip()
        if "has no associated email address" in body:
            return None
    except Exception as e:
        print("Admin get-email failed:", e, flush=True)
    return get_user_email(username)

def random_code():
    return "%06d" % secrets.randbelow(1000000)

def send_code_email(to_addr, code, purpose):
    try:
        with open(SMTP_URI_FILE, "r") as f:
            uri = f.read().strip()
        parsed = urllib.parse.urlsplit(uri)
        host = parsed.hostname
        port = parsed.port or 465
        sender = urllib.parse.unquote(parsed.username or "")
        password = urllib.parse.unquote(parsed.password or "")
        if parsed.scheme != "smtps" or not host or not sender or not password:
            print("SMTP is not configured for code email", flush=True)
            return False
        if purpose == "recovery":
            action = "reset the password for your Moon Burst Matrix account"
        else:
            action = "add this address as the recovery email for your Moon Burst Matrix account"
        msg = EmailMessage()
        msg["From"] = sender
        msg["To"] = to_addr
        msg["Subject"] = "Your Moon Burst verification code"
        msg.set_content(
            "Use this code to " + action + ": " + code + "\n\n"
            "This code expires in 10 minutes. If you did not request it, ignore this message.\n"
        )
        context = ssl.create_default_context()
        with smtplib.SMTP_SSL(host, port, timeout=15, context=context) as smtp:
            smtp.login(sender, password)
            smtp.send_message(msg)
        return True
    except Exception as e:
        print("Error sending code email:", e, flush=True)
        return False

def create_code(purpose, username, email, extra=None):
    key = (purpose, username.lower())
    now = time.time()
    with CODE_LOCK:
        for k in [k for k, v in CODE_PENDING.items() if v["expires"] < now]:
            CODE_PENDING.pop(k, None)
        existing = CODE_PENDING.get(key)
        if existing and now - existing["sent"] < CODE_COOLDOWN:
            return None, "Please wait a minute before requesting another code."
        while len(CODE_PENDING) >= MAX_PENDING:
            CODE_PENDING.pop(next(iter(CODE_PENDING)))
        code = random_code()
        record = {
            "code": code,
            "email": email,
            "expires": now + CODE_TTL,
            "sent": now,
            "attempts": 0,
        }
        if extra:
            record.update(extra)
        CODE_PENDING[key] = record
        return code, None

def clear_code(purpose, username):
    with CODE_LOCK:
        CODE_PENDING.pop((purpose, username.lower()), None)

def verify_code(purpose, username, code):
    key = (purpose, username.lower())
    now = time.time()
    with CODE_LOCK:
        record = CODE_PENDING.get(key)
        if not record or record["expires"] < now:
            CODE_PENDING.pop(key, None)
            return None, "That code expired. Request a new code."
        record["attempts"] += 1
        if record["attempts"] > MAX_CODE_ATTEMPTS:
            CODE_PENDING.pop(key, None)
            return None, "Too many wrong codes. Request a new code."
        if not secrets.compare_digest(str(record["code"]), str(code or "").strip()):
            return None, "That code is not correct."
        CODE_PENDING.pop(key, None)
        return record, None

def valid_email(address):
    value = str(address or "").strip()
    if not value or any(c.isspace() for c in value) or value.count("@") != 1:
        return False
    local, domain = value.split("@", 1)
    return bool(local and domain and "." in domain)

def get_audiobookshelf_token():
    try:
        if not os.path.exists(ABS_DB): return None
        conn = sqlite3.connect(ABS_DB)
        cur = conn.cursor()
        cur.execute("SELECT id, token FROM users WHERE type = 'root' LIMIT 1")
        row = cur.fetchone()
        if not row: conn.close(); return None
        user_id, token = row[0], row[1]
        if not token:
            token = "abs_portal_" + secrets.token_hex(24)
            cur.execute("UPDATE users SET token = ? WHERE id = ?;", (token, user_id))
            conn.commit()
        conn.close()
        return token
    except Exception: return None

def provision_audiobookshelf_user(username, password, email=""):
    abs_token = get_audiobookshelf_token()
    if not abs_token: return False
    try:
        abs_payload = json.dumps({
            "username": username,
            "password": password,
            "email": email,
            "type": "user",
            "isActive": True,
            "permissions": {"download": True, "update": False, "delete": False, "upload": False, "accessAllLibraries": True, "accessAllTags": True}
        }).encode("utf-8")
        abs_req = urllib.request.Request("http://127.0.0.1:8000/api/users", data=abs_payload, headers={"Content-Type": "application/json", "Authorization": "Bearer " + abs_token})
        urllib.request.urlopen(abs_req)
        return True
    except Exception: return False

def reset_audiobookshelf_password(username, new_password):
    abs_token = get_audiobookshelf_token()
    if not abs_token: return False
    try:
        conn = sqlite3.connect(ABS_DB)
        cur = conn.cursor()
        cur.execute("SELECT id FROM users WHERE LOWER(username) = LOWER(?)", (username,))
        row = cur.fetchone()
        conn.close()
        if not row: return False
        uid = row[0]
        abs_payload = json.dumps({"password": new_password}).encode("utf-8")
        abs_req = urllib.request.Request(f"http://127.0.0.1:8000/api/users/{uid}", data=abs_payload, headers={"Content-Type": "application/json", "Authorization": "Bearer " + abs_token}, method="PATCH")
        urllib.request.urlopen(abs_req)
        print(f"Audiobookshelf password reset for {username}")
        return True
    except Exception as e:
        print("Audiobookshelf password reset error:", e)
        return False

HTML_PAGE = """<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Portal - Moon Burst Hub</title>
  <style>
    *, *::before, *::after { box-sizing: border-box !important; }
    body {
      font-family: system-ui, -apple-system, sans-serif;
      background-color: #0F0F0F;
      color: #F7F700;
      display: flex;
      justify-content: center;
      align-items: center;
      min-height: 100vh;
      margin: 0;
      padding: 20px;
    }
    .card {
      background-color: #12131c;
      padding: 2.5rem;
      border-radius: 8px;
      box-shadow: 0 0 0 5px #003399;
      max-width: 440px;
      width: 100%;
      display: flex;
      flex-direction: column;
      gap: 1.25rem;
    }
    h1 { color: #F7F700; font-size: 1.8rem; font-weight: 800; margin: 0; text-align: center; }
    .subtitle { color: #FABD2F; font-size: 0.9rem; text-align: center; margin: 0; opacity: 0.85; }
    .tabs { display: flex; gap: 8px; border-bottom: 2px solid #003399; padding-bottom: 8px; margin-bottom: 8px; }
    .tab-btn {
      all: unset; cursor: pointer; padding: 6px 12px; font-size: 14px; font-weight: bold; color: #888; border-radius: 4px;
    }
    .tab-btn.active { color: #F7F700; background-color: #003399; }
    .field-group { display: flex; flex-direction: column; gap: 6px; }
    label { font-size: 14px; font-weight: bold; color: #F7F700; }
    input {
      all: unset; box-sizing: border-box; width: 100%; height: 48px; padding: 0 14px; border-radius: 8px;
      background-color: #0F0F0F; box-shadow: 0 0 0 5px #003399; color: #F7F700; font-size: 15px;
      transition: box-shadow 0.15s ease-in-out;
    }
    input:focus { box-shadow: 0 0 0 5px #F7F700, 0 0 25px 6px rgba(247, 247, 0, 0.75); }
    .btn {
      all: unset; box-sizing: border-box; display: flex; align-items: center; justify-content: center;
      background-color: #0F0F0F; color: #F7F700; box-shadow: 0 0 0 5px #003399; border-radius: 8px;
      padding: 14px 20px; font-size: 15px; font-weight: bold; cursor: pointer; text-align: center;
      margin-top: 6px; transition: box-shadow 0.15s ease-in-out, transform 0.15s ease-in-out; text-decoration: none;
    }
    .btn:hover, .btn:focus { box-shadow: 0 0 0 5px #F7F700, 0 0 25px 6px rgba(247, 247, 0, 0.75); transform: scale(1.01); }
    .btn:disabled { opacity: 0.5; cursor: not-allowed; transform: none; }
    .secondary-link { color: #FABD2F; text-align: center; font-size: 13px; text-decoration: none; margin-top: 4px; display: inline-block; cursor: pointer; }
    .secondary-link:hover { text-decoration: underline; color: #F7F700; }
    .msg-box { display: none; padding: 12px; border-radius: 6px; font-size: 14px; font-weight: bold; text-align: center; word-break: break-word; }
    .error-box { background-color: #3b1111; color: #f87171; border: 1px solid #f87171; }
    .success-box { background-color: #0d2b16; color: #4ade80; border: 1px solid #4ade80; }
  </style>
</head>
<body>
  <div class="card">
    <div>
      <h1>Moon Burst</h1>
      <p id="page-subtitle" class="subtitle">Account Portal</p>
    </div>

    <div class="tabs">
      <button type="button" id="tab-reg" class="tab-btn active" onclick="switchTab('reg')">✨ Register / Sync</button>
      <button type="button" id="tab-rec" class="tab-btn" onclick="switchTab('rec')">🔑 Forgot Password</button>
    </div>

    <div id="error-box" class="msg-box error-box"></div>
    <div id="success-box" class="msg-box success-box"></div>

    <!-- REGISTRATION FORM -->
    <form id="reg-form" onsubmit="handleRegister(event)" style="display: flex; flex-direction: column; gap: 14px;">
      <div class="field-group">
        <label for="username">Desired Username</label>
        <input type="text" id="username" placeholder="e.g. alice" required autocomplete="username" />
      </div>

      <div class="field-group">
        <label for="password">Password</label>
        <input type="password" id="password" placeholder="••••••••••••" required autocomplete="new-password" />
      </div>

      <div class="field-group">
        <label for="email">Recovery Email <span style="font-size:12px; font-weight:normal; opacity:0.8;">(needed for password resets)</span></label>
        <input type="email" id="email" placeholder="alice@gmail.com" autocomplete="email" required />
      </div>

      <div class="field-group">
        <label for="invite-token">Invite Code</label>
        <input type="password" id="invite-token" placeholder="Enter registration secret..." required />
      </div>

      <button type="submit" id="submit-btn" class="btn">✨ Create / Sync Account</button>
      
      <div style="text-align: center; margin-top: 6px;">
        <a href="https://matrix.moonburst.net" class="secondary-link">Already have an account? Log in here →</a>
      </div>

      <div style="text-align: center; margin-top: 6px;">
        <a onclick="showLinkForm()" class="secondary-link">Set or change my recovery email →</a>
      </div>
    </form>

    <!-- REGISTRATION STEP 2: VERIFY EMAIL -->
    <form id="reg-verify-form" onsubmit="handleLinkEmail(event)" style="display: none; flex-direction: column; gap: 14px;">
      <p id="reg-verify-text" class="subtitle"></p>
      <div class="field-group">
        <label for="reg-verify-password">Password</label>
        <input type="password" id="reg-verify-password" placeholder="••••••••••••" autocomplete="current-password" required />
      </div>
      <button type="submit" id="reg-verify-btn" class="btn">✅ Finish Linking Email</button>
      <div style="text-align: center; margin-top: 6px;">
        <a onclick="handleResendLink(event)" class="secondary-link">Resend verification email</a>
      </div>
    </form>

    <!-- RECOVERY STEP 1: REQUEST LINK -->
    <form id="rec-req-form" onsubmit="handleRequestCode(event)" style="display: none; flex-direction: column; gap: 14px;">
      <div class="field-group">
        <label for="rec-username">Your Matrix Username</label>
        <input type="text" id="rec-username" placeholder="e.g. alice" required />
      </div>
      <button type="submit" id="rec-send-btn" class="btn">📧 Send Recovery Code</button>
      <div style="text-align: center; margin-top: 6px;">
        <a onclick="switchTab('reg')" class="secondary-link">Back to registration</a>
      </div>
      <div style="text-align: center;">
        <a onclick="showLinkForm()" class="secondary-link">Set or change my recovery email →</a>
      </div>
    </form>

    <!-- LINK STEP 1: ADD OR CHANGE THE RECOVERY EMAIL ON AN EXISTING ACCOUNT -->
    <form id="link-form" onsubmit="handleStartLink(event)" style="display: none; flex-direction: column; gap: 14px;">
      <p class="subtitle">Add or change the email used for password resets. Your current password is required.</p>
      <div class="field-group">
        <label for="link-username">Matrix Username</label>
        <input type="text" id="link-username" placeholder="e.g. alice" autocomplete="username" required />
      </div>
      <div class="field-group">
        <label for="link-password">Current Password</label>
        <input type="password" id="link-password" placeholder="••••••••••••" autocomplete="current-password" required />
      </div>
      <div class="field-group">
        <label for="link-email">Recovery Email</label>
        <input type="email" id="link-email" placeholder="alice@gmail.com" autocomplete="email" required />
      </div>
      <button type="submit" id="link-start-btn" class="btn">📧 Send Verification Link</button>
      <div style="text-align: center; margin-top: 6px;">
        <a onclick="switchTab('rec')" class="secondary-link">Back to password reset</a>
      </div>
    </form>

    <!-- LINK STEP 2: CONFIRM AFTER CLICKING THE EMAILED LINK -->
    <form id="link-verify-form" onsubmit="handleFinishLink(event)" style="display: none; flex-direction: column; gap: 14px;">
      <p id="link-verify-text" class="subtitle"></p>
      <div class="field-group">
        <label for="link-verify-password">Current Password</label>
        <input type="password" id="link-verify-password" placeholder="••••••••••••" autocomplete="current-password" required />
      </div>
      <button type="submit" id="link-finish-btn" class="btn">✅ Finish Linking Email</button>
      <div style="text-align: center; margin-top: 6px;">
        <a onclick="handleResendLink(event)" class="secondary-link">Resend verification email</a>
      </div>
    </form>

    <!-- RECOVERY STEP 2: NEW PASSWORD AFTER CLICKING THE EMAILED LINK -->
    <form id="rec-verify-form" onsubmit="handleVerifyReset(event)" style="display: none; flex-direction: column; gap: 14px;">
      <p class="subtitle">Open the reset link we just emailed you, then choose a new password here.</p>
      <div class="field-group">
        <label for="rec-new-password">New Password</label>
        <input type="password" id="rec-new-password" placeholder="••••••••••••" required />
      </div>
      <button type="submit" id="rec-submit-btn" class="btn">🔒 Reset Password</button>
    </form>

    <div id="success-actions" style="display: none; flex-direction: column; gap: 12px;">
      <a href="https://matrix.moonburst.net" class="btn">🚀 Open Matrix Chat (Sable)</a>
      <a href="https://audiobooks.moonburst.net" class="btn">🎧 Open Audiobookshelf</a>
    </div>
  </div>

  <script>
    let activeRecoveryUser = "";
    let pendingLinkId = "";

    function switchTab(tab) {
      document.getElementById("error-box").style.display = "none";
      document.getElementById("success-box").style.display = "none";
      document.getElementById("success-actions").style.display = "none";

      if (tab === 'reg') {
        document.getElementById("tab-reg").classList.add("active");
        document.getElementById("tab-rec").classList.remove("active");
        document.getElementById("reg-form").style.display = "flex";
        document.getElementById("reg-verify-form").style.display = "none";
        document.getElementById("rec-req-form").style.display = "none";
        document.getElementById("rec-verify-form").style.display = "none";
        document.getElementById("link-form").style.display = "none";
        document.getElementById("link-verify-form").style.display = "none";
        document.getElementById("page-subtitle").textContent = "Matrix Chat & Audiobooks Registration";
      } else {
        document.getElementById("tab-rec").classList.add("active");
        document.getElementById("tab-reg").classList.remove("active");
        document.getElementById("reg-form").style.display = "none";
        document.getElementById("reg-verify-form").style.display = "none";
        document.getElementById("rec-req-form").style.display = "flex";
        document.getElementById("rec-verify-form").style.display = "none";
        document.getElementById("link-form").style.display = "none";
        document.getElementById("link-verify-form").style.display = "none";
        document.getElementById("page-subtitle").textContent = "Reset Account Password";
      }
    }

    function showLinkForm() {
      document.getElementById("error-box").style.display = "none";
      document.getElementById("success-box").style.display = "none";
      document.getElementById("success-actions").style.display = "none";
      document.getElementById("reg-form").style.display = "none";
      document.getElementById("reg-verify-form").style.display = "none";
      document.getElementById("rec-req-form").style.display = "none";
      document.getElementById("rec-verify-form").style.display = "none";
      document.getElementById("link-form").style.display = "flex";
      document.getElementById("link-verify-form").style.display = "none";
      document.getElementById("tab-rec").classList.add("active");
      document.getElementById("tab-reg").classList.remove("active");
      document.getElementById("page-subtitle").textContent = "Recovery Email";
    }

    if (window.location.search.includes("tab=recovery")) {
      switchTab("rec");
    }

    async function handleRegister(e) {
      e.preventDefault();
      const errBox = document.getElementById("error-box");
      const succBox = document.getElementById("success-box");
      const btn = document.getElementById("submit-btn");
      errBox.style.display = "none"; succBox.style.display = "none";

      let username = document.getElementById("username").value.trim().toLowerCase();
      if (username.startsWith("@")) username = username.substring(1);
      if (username.includes(":")) username = username.split(":")[0];
      const password = document.getElementById("password").value;
      const email = document.getElementById("email").value.trim();
      const token = document.getElementById("invite-token").value.trim();

      if (!username || !password || !token) {
        errBox.textContent = "Please fill in all fields.";
        errBox.style.display = "block";
        return;
      }

      btn.disabled = true; btn.textContent = "Setting up accounts...";
      try {
        const endpoint = window.location.pathname.startsWith("/register") ? "/register/api" : "/api/register";
        const res = await fetch(endpoint, {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ username, password, email, token })
        });
        const data = await res.json();
        if (res.ok && data.success) {
          document.getElementById("reg-form").style.display = "none";
          if (data.email_pending) {
            pendingLinkId = data.pending_id;
            document.getElementById("reg-verify-text").textContent =
              "We emailed a verification link to " + data.masked_email +
              ". Open it, then enter your password here to finish linking your email (needed for password resets).";
            document.getElementById("reg-verify-form").style.display = "flex";
            succBox.innerHTML = "🎉 Account <strong>" + data.user_id + "</strong> created. One more step: verify your email.";
            succBox.style.display = "block";
          } else {
            succBox.innerHTML = "🎉 Account <strong>" + data.user_id + "</strong> ready for Matrix & Audiobooks!";
            succBox.style.display = "block";
            document.getElementById("success-actions").style.display = "flex";
          }
        } else {
          errBox.textContent = data.error || "Registration failed. Check your token.";
          errBox.style.display = "block";
          btn.disabled = false; btn.textContent = "✨ Create / Sync Account";
        }
      } catch (err) {
        errBox.textContent = "Network error connecting to registration service.";
        errBox.style.display = "block";
        btn.disabled = false; btn.textContent = "✨ Create / Sync Account";
      }
    }

    async function handleLinkEmail(e) {
      e.preventDefault();
      const errBox = document.getElementById("error-box");
      const succBox = document.getElementById("success-box");
      const btn = document.getElementById("reg-verify-btn");
      errBox.style.display = "none"; succBox.style.display = "none";

      const password = document.getElementById("reg-verify-password").value;
      btn.disabled = true; btn.textContent = "Linking email...";
      try {
        const res = await fetch("/api/register/link", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pending_id: pendingLinkId, password })
        });
        const data = await res.json();
        if (res.ok && data.success) {
          document.getElementById("reg-verify-form").style.display = "none";
          succBox.innerHTML = "✅ Email verified. Account ready for Matrix & Audiobooks!";
          succBox.style.display = "block";
          document.getElementById("success-actions").style.display = "flex";
        } else {
          errBox.textContent = data.error || "Could not verify your email.";
          errBox.style.display = "block";
          btn.disabled = false; btn.textContent = "✅ Finish Linking Email";
        }
      } catch (err) {
        errBox.textContent = "Network error connecting to the portal.";
        errBox.style.display = "block";
        btn.disabled = false; btn.textContent = "✅ Finish Linking Email";
      }
    }

    async function handleResendLink(e) {
      e.preventDefault();
      const errBox = document.getElementById("error-box");
      const succBox = document.getElementById("success-box");
      errBox.style.display = "none"; succBox.style.display = "none";
      try {
        const res = await fetch("/api/register/resend", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pending_id: pendingLinkId })
        });
        const data = await res.json();
        if (res.ok && data.success) {
          succBox.textContent = data.message || "Verification link resent.";
          succBox.style.display = "block";
        } else {
          errBox.textContent = data.error || "Could not resend the link.";
          errBox.style.display = "block";
        }
      } catch (err) {
        errBox.textContent = "Network error connecting to the portal.";
        errBox.style.display = "block";
      }
    }

    async function handleStartLink(e) {
      e.preventDefault();
      const errBox = document.getElementById("error-box");
      const succBox = document.getElementById("success-box");
      const btn = document.getElementById("link-start-btn");
      errBox.style.display = "none"; succBox.style.display = "none";

      let username = document.getElementById("link-username").value.trim().toLowerCase();
      if (username.startsWith("@")) username = username.substring(1);
      if (username.includes(":")) username = username.split(":")[0];
      const password = document.getElementById("link-password").value;
      const email = document.getElementById("link-email").value.trim();

      btn.disabled = true; btn.textContent = "Sending link...";
      try {
        const res = await fetch("/api/link/start", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ username, password, email })
        });
        const data = await res.json();
        if (res.ok && data.success) {
          if (data.already_linked) {
            document.getElementById("link-password").value = "";
            document.getElementById("link-form").style.display = "none";
            succBox.textContent = data.message || "Recovery email connected.";
            succBox.style.display = "block";
            document.getElementById("success-actions").style.display = "flex";
            return;
          }
          pendingLinkId = data.pending_id;
          document.getElementById("link-password").value = "";
          document.getElementById("link-form").style.display = "none";
          document.getElementById("link-verify-text").textContent =
            "We emailed a verification link to " + data.masked_email +
            ". Open it, then enter your current password here to finish linking your recovery email.";
          document.getElementById("link-verify-form").style.display = "flex";
          succBox.textContent = data.message || "Verification link sent.";
          succBox.style.display = "block";
        } else {
          errBox.textContent = data.error || "Could not start linking that email.";
          errBox.style.display = "block";
          btn.disabled = false; btn.textContent = "📧 Send Verification Link";
        }
      } catch (err) {
        errBox.textContent = "Network error connecting to the portal.";
        errBox.style.display = "block";
        btn.disabled = false; btn.textContent = "📧 Send Verification Link";
      }
    }

    async function handleFinishLink(e) {
      e.preventDefault();
      const errBox = document.getElementById("error-box");
      const succBox = document.getElementById("success-box");
      const btn = document.getElementById("link-finish-btn");
      errBox.style.display = "none"; succBox.style.display = "none";

      const password = document.getElementById("link-verify-password").value;
      btn.disabled = true; btn.textContent = "Linking email...";
      try {
        const res = await fetch("/api/register/link", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pending_id: pendingLinkId, password })
        });
        const data = await res.json();
        if (res.ok && data.success) {
          document.getElementById("link-verify-form").style.display = "none";
          succBox.innerHTML = "✅ Recovery email verified. You can now reset your password by email.";
          succBox.style.display = "block";
          document.getElementById("success-actions").style.display = "flex";
        } else {
          errBox.textContent = data.error || "Could not link your email.";
          errBox.style.display = "block";
          btn.disabled = false; btn.textContent = "✅ Finish Linking Email";
        }
      } catch (err) {
        errBox.textContent = "Network error connecting to the portal.";
        errBox.style.display = "block";
        btn.disabled = false; btn.textContent = "✅ Finish Linking Email";
      }
    }

    async function handleRequestCode(e) {
      e.preventDefault();
      const errBox = document.getElementById("error-box");
      const succBox = document.getElementById("success-box");
      const btn = document.getElementById("rec-send-btn");
      errBox.style.display = "none"; succBox.style.display = "none";

      let username = document.getElementById("rec-username").value.trim().toLowerCase();
      if (username.startsWith("@")) username = username.substring(1);
      if (username.includes(":")) username = username.split(":")[0];
      activeRecoveryUser = username;

      btn.disabled = true; btn.textContent = "Sending code...";
      try {
        const res = await fetch("/api/recovery/request", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ username })
        });
        const data = await res.json();
        if (res.ok && data.success) {
          document.getElementById("rec-req-form").style.display = "none";
          document.getElementById("rec-verify-form").style.display = "flex";
          succBox.textContent = data.message || "Recovery code sent to your registered email!";
          succBox.style.display = "block";
        } else {
          errBox.textContent = data.error || "Could not find registered email for this user.";
          errBox.style.display = "block";
          btn.disabled = false; btn.textContent = "📧 Send Recovery Code";
        }
      } catch (err) {
        errBox.textContent = "Network error connecting to server.";
        errBox.style.display = "block";
        btn.disabled = false; btn.textContent = "📧 Send Recovery Code";
      }
    }

    async function handleVerifyReset(e) {
      e.preventDefault();
      const errBox = document.getElementById("error-box");
      const succBox = document.getElementById("success-box");
      const btn = document.getElementById("rec-submit-btn");
      errBox.style.display = "none"; succBox.style.display = "none";

      const new_password = document.getElementById("rec-new-password").value;

      btn.disabled = true; btn.textContent = "Resetting password...";
      try {
        const res = await fetch("/api/recovery/complete", {
          method: "POST", headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ username: activeRecoveryUser, new_password })
        });
        const data = await res.json();
        if (res.ok && data.success) {
          document.getElementById("rec-verify-form").style.display = "none";
          succBox.innerHTML = "✅ Password reset successfully! You can now log into Matrix and Audiobooks.";
          succBox.style.display = "block";
          document.getElementById("success-actions").style.display = "flex";
        } else {
          errBox.textContent = data.error || "Invalid or expired code.";
          errBox.style.display = "block";
          btn.disabled = false; btn.textContent = "🔒 Reset Password";
        }
      } catch (err) {
        errBox.textContent = "Network error connecting to server.";
        errBox.style.display = "block";
        btn.disabled = false; btn.textContent = "🔒 Reset Password";
      }
    }
  </script>
</body>
</html>
"""

class RegisterHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def do_GET(self):
        if self.path == "/" or self.path.startswith("/register"):
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(HTML_PAGE.encode("utf-8"))
        else:
            self.send_response(404)
            self.end_headers()

    def _cors(self):
        origin = self.headers.get("Origin", "")
        if origin in CORS_ORIGINS:
            self.send_header("Access-Control-Allow-Origin", origin)
            self.send_header("Vary", "Origin")
            self.send_header("Access-Control-Allow-Methods", "POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")

    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _json(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self._cors()
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        try:
            content_len = int(self.headers.get("Content-Length", 0))
        except (TypeError, ValueError):
            content_len = 0
        if content_len > MAX_BODY_BYTES:
            self._json(413, {"success": False, "error": "Request body too large."})
            return
        try:
            post_body = self.rfile.read(content_len).decode("utf-8") if content_len else ""
            req_data = json.loads(post_body) if post_body else {}
        except (UnicodeDecodeError, json.JSONDecodeError):
            self._json(400, {"success": False, "error": "Invalid JSON body."})
            return

        # In-app code flow used by Sable (web and desktop).
        if self.path.endswith("/code/recovery/request"):
            username = normalize_username(req_data.get("username", ""))
            generic = {"success": True, "message": "If that account has a recovery email, a code has been sent to it."}
            if not username:
                self._json(200, generic)
                return
            email = get_account_email(username)
            if not email:
                self._json(200, generic)
                return
            code, err = create_code("recovery", username, email)
            if err:
                self._json(429, {"success": False, "error": err})
                return
            if not send_code_email(email, code, "recovery"):
                clear_code("recovery", username)
                self._json(500, {"success": False, "error": "Could not send the email. Please try again later."})
                return
            self._json(200, {"success": True, "message": "Code sent to " + mask_email(email) + "."})
            return

        if self.path.endswith("/code/recovery/complete"):
            username = normalize_username(req_data.get("username", ""))
            code = str(req_data.get("code", "")).strip()
            new_password = req_data.get("new_password", "")
            if not username:
                self._json(400, {"success": False, "error": "Enter your Matrix username."})
                return
            if len(new_password) < 8:
                self._json(400, {"success": False, "error": "Please use at least 8 characters."})
                return
            if any(c.isspace() for c in new_password):
                self._json(400, {"success": False, "error": "Please use a password without spaces."})
                return
            record, err = verify_code("recovery", username, code)
            if err:
                self._json(400, {"success": False, "error": err})
                return
            try:
                admin_command("!admin users reset-password " + admin_user_id(username) + " " + new_password)
            except Exception as e:
                print("Admin password reset failed:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not reset the password. Please try again later."})
                return
            if not reset_audiobookshelf_password(username, new_password):
                print("Warning: Audiobookshelf password reset failed for " + username, flush=True)
            self._json(200, {"success": True, "message": "Password reset. You can now sign in."})
            return

        if self.path.endswith("/code/email/request"):
            username = normalize_username(req_data.get("username", ""))
            password = req_data.get("password", "")
            email = str(req_data.get("email", "")).strip()
            if not username or not password:
                self._json(400, {"success": False, "error": "Enter your username and password."})
                return
            if not valid_email(email) or any(c in email for c in "\r\n <>,;\""):
                self._json(400, {"success": False, "error": "Please enter a valid email address."})
                return
            try:
                access_token = matrix_login(username, password)
            except urllib.error.HTTPError as e:
                code = matrix_errcode(e)
                if e.code in (401, 403) or code in ("M_FORBIDDEN", "M_UNAUTHORIZED", "M_USER_DEACTIVATED"):
                    self._json(401, {"success": False, "error": "That username or password is not correct."})
                else:
                    print("Portal login failed:", e.code, code, flush=True)
                    self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            except Exception as e:
                print("Portal login error:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            try:
                matrix_call("/logout", {}, token=access_token)
            except Exception:
                pass
            code, err = create_code("email", username, email)
            if err:
                self._json(429, {"success": False, "error": err})
                return
            if not send_code_email(email, code, "email"):
                clear_code("email", username)
                self._json(500, {"success": False, "error": "Could not send the email. Please try again later."})
                return
            self._json(200, {
                "success": True,
                "masked_email": mask_email(email),
                "message": "Code sent to " + mask_email(email) + ".",
            })
            return

        if self.path.endswith("/code/email/complete"):
            username = normalize_username(req_data.get("username", ""))
            email = str(req_data.get("email", "")).strip()
            code = str(req_data.get("code", "")).strip()
            if not username or not valid_email(email):
                self._json(400, {"success": False, "error": "Enter a valid email address."})
                return
            record, err = verify_code("email", username, code)
            if err:
                self._json(400, {"success": False, "error": err})
                return
            if (record.get("email") or "").lower() != email.lower():
                self._json(400, {"success": False, "error": "That email does not match the code request."})
                return
            try:
                admin_command("!admin users change-email " + admin_user_id(username) + " " + email)
            except Exception as e:
                print("Admin email change failed:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not save the recovery email. Please try again later."})
                return
            save_user_email(username, email)
            self._json(200, {"success": True, "email": email, "message": "Recovery email saved."})
            return

        # 1. Recovery: ask continuwuity to email its own reset link
        if self.path.endswith("/recovery/request"):
            username = req_data.get("username", "").strip().lower()
            email = get_user_email(username)
            # Answer the same way whether or not the account exists, so this
            # endpoint cannot be used to enumerate registered usernames.
            generic = {"success": True, "message": "If a recovery email is on file, a reset link has been sent."}
            if not email:
                self._json(200, generic)
                return
            now = time.time()
            record = RESET_PENDING.get(username)
            if record and now - record.get("sent", 0) < RECOVERY_COOLDOWN:
                self._json(429, {"success": False, "error": "Please wait a minute before requesting another link."})
                return
            prune_pending()
            try:
                sid, client_secret = request_password_reset(email)
            except urllib.error.HTTPError as e:
                code = matrix_errcode(e)
                if code == "M_THREEPID_NOT_FOUND":
                    # The stored address is not a validated 3PID on the homeserver,
                    # so no reset can ever be sent to it: forget it and answer
                    # exactly like an unknown account would.
                    delete_user_email(username)
                    self._json(200, generic)
                else:
                    print("Password reset request failed:", e.code, code, flush=True)
                    self._json(500, {"success": False, "error": "Could not start the reset. Please try again later."})
                return
            except Exception as e:
                print("Password reset request error:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            with PENDING_LOCK:
                RESET_PENDING[username] = {
                    "sid": sid, "client_secret": client_secret, "email": email,
                    "sent": now, "expires": now + RECOVERY_TTL,
                }
            self._json(200, {"success": True, "message": f"Reset link sent to {mask_email(email)}. Open the link, then set a new password here."})
            return

        # 2. Recovery: set the password once the emailed link has been opened
        if self.path.endswith("/recovery/complete"):
            username = req_data.get("username", "").strip().lower()
            new_password = req_data.get("new_password", "")
            with PENDING_LOCK:
                record = RESET_PENDING.get(username)
            if not record or time.time() > record["expires"]:
                self._json(400, {"success": False, "error": "Request a reset link first."})
                return
            if len(new_password) < 8:
                self._json(400, {"success": False, "error": "Please use at least 8 characters."})
                return
            try:
                matrix_call(
                    "/account/password",
                    {
                        "new_password": new_password,
                        "logout_devices": False,
                        "auth": {
                            "type": "m.login.email.identity",
                            "threepid_creds": {"sid": record["sid"], "client_secret": record["client_secret"]},
                        },
                    },
                )
            except urllib.error.HTTPError as e:
                code = matrix_errcode(e)
                if e.code in (401, 403) or code in ("M_UNAUTHORIZED", "M_FORBIDDEN", "M_THREEPID_AUTH_FAILED"):
                    self._json(400, {"success": False, "error": "Open the reset link we emailed you first, then try again."})
                else:
                    print("Matrix password reset failed:", e.code, code, flush=True)
                    self._json(500, {"success": False, "error": "Could not update your Matrix password. Please contact the admin."})
                return
            except Exception as e:
                print("Matrix password reset error:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            if not reset_audiobookshelf_password(username, new_password):
                print(f"Warning: Audiobookshelf password reset failed for {username}", flush=True)
            with PENDING_LOCK:
                RESET_PENDING.pop(username, None)
            self._json(200, {"success": True})
            return

        # 2b. Existing accounts: link or change their own recovery address
        if self.path.endswith("/link/start"):
            username = req_data.get("username", "").strip().lower()
            if username.startswith("@"): username = username[1:]
            if ":" in username: username = username.split(":")[0]
            password = req_data.get("password", "")
            email = req_data.get("email", "").strip()

            if not username or not password:
                self._json(400, {"success": False, "error": "Enter your username and password."})
                return
            if email.count("@") != 1 or any(c in email for c in "\r\n <>,;"):
                self._json(400, {"success": False, "error": "Please enter a valid email address."})
                return
            now = time.time()
            with PENDING_LOCK:
                for key in [k for k, sent in LINK_REQUESTS.items() if now - sent > RECOVERY_TTL]:
                    LINK_REQUESTS.pop(key, None)
                last = LINK_REQUESTS.get(username, 0)
            if now - last < LINK_COOLDOWN:
                self._json(429, {"success": False, "error": "Please wait a minute before requesting another link."})
                return
            try:
                access_token = matrix_login(username, password)
            except urllib.error.HTTPError as e:
                code = matrix_errcode(e)
                if e.code in (401, 403) or code in ("M_FORBIDDEN", "M_UNAUTHORIZED", "M_USER_DEACTIVATED"):
                    self._json(401, {"success": False, "error": "That username or password is not correct."})
                else:
                    print("Portal login failed:", e.code, code, flush=True)
                    self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            except Exception as e:
                print("Portal login error:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            if email.lower() in account_emails(access_token):
                save_user_email(username, email)
                self._json(200, {
                    "success": True,
                    "already_linked": True,
                    "masked_email": mask_email(email),
                    "message": f"{mask_email(email)} is already verified on your Matrix account, so the portal now sends resets to it.",
                })
                return
            try:
                sid, client_secret = start_email_link(access_token, email)
            except urllib.error.HTTPError as e:
                code = matrix_errcode(e)
                if code == "M_THREEPID_IN_USE":
                    self._json(400, {"success": False, "error": "That email is already linked to another account."})
                elif code in ("M_THREEPID_MEDIUM_NOT_SUPPORTED", "M_UNRECOGNIZED"):
                    self._json(500, {"success": False, "error": "Email linking is not available right now. Please contact the admin."})
                else:
                    print("Email link request failed:", e.code, code, flush=True)
                    self._json(500, {"success": False, "error": "Could not send the verification email. Please try again later."})
                return
            except Exception as e:
                print("Email link request error:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            prune_pending()
            pending_id = secrets.token_urlsafe(18)
            with PENDING_LOCK:
                LINK_REQUESTS[username] = now
                while len(LINK_REQUESTS) > MAX_PENDING:
                    LINK_REQUESTS.pop(next(iter(LINK_REQUESTS)))
                LINK_PENDING[pending_id] = {
                    "sid": sid, "client_secret": client_secret,
                    "access_token": access_token, "username": username,
                    "email": email, "sent": now, "expires": now + PENDING_TTL,
                }
            self._json(200, {
                "success": True,
                "pending_id": pending_id,
                "masked_email": mask_email(email),
                "message": f"Verification link sent to {mask_email(email)}.",
            })
            return

        # 3. Finish linking the recovery email after the user clicks the link
        if self.path.endswith("/register/link"):
            pending_id = req_data.get("pending_id", "")
            password = req_data.get("password", "")
            with PENDING_LOCK:
                record = LINK_PENDING.get(pending_id)
            if not record or time.time() > record["expires"]:
                self._json(400, {"success": False, "error": "This verification link expired. Please request a new one."})
                return
            # The address may already be verified on this account (added from
            # Element, or bound on a previous attempt): adopt it and skip the
            # bind, which would fail with M_THREEPID_IN_USE otherwise.
            if record["email"].lower() in account_emails(record["access_token"]):
                save_user_email(record["username"], record["email"])
                with PENDING_LOCK:
                    LINK_PENDING.pop(pending_id, None)
                self._json(200, {"success": True, "email": record["email"], "already_linked": True})
                return
            try:
                matrix_call(
                    "/account/3pid/add",
                    {
                        "sid": record["sid"],
                        "client_secret": record["client_secret"],
                        "auth": {
                            "type": "m.login.password",
                            "identifier": {"type": "m.id.user", "user": record["username"]},
                            "password": password,
                        },
                    },
                    token=record["access_token"],
                )
            except urllib.error.HTTPError as e:
                code = matrix_errcode(e)
                if code == "M_THREEPID_AUTH_FAILED":
                    self._json(400, {"success": False, "error": "Open the link we emailed you first, then try again."})
                elif e.code == 401 or code == "M_FORBIDDEN":
                    self._json(401, {"success": False, "error": "That password is not correct."})
                elif code in ("M_THREEPID_IN_USE", "M_THREEPID_MEDIUM_NOT_SUPPORTED"):
                    self._json(400, {"success": False, "error": "That email is already linked to another account."})
                else:
                    print("Email link failed:", e.code, code, flush=True)
                    self._json(500, {"success": False, "error": "Could not link your email. Please try again."})
                return
            except Exception as e:
                print("Email link error:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not reach the homeserver."})
                return
            save_user_email(record["username"], record["email"])
            with PENDING_LOCK:
                LINK_PENDING.pop(pending_id, None)
            self._json(200, {"success": True, "email": record["email"]})
            return

        # 3b. Resend the verification link for a pending registration
        if self.path.endswith("/register/resend"):
            pending_id = req_data.get("pending_id", "")
            with PENDING_LOCK:
                record = LINK_PENDING.get(pending_id)
            if not record or time.time() > record["expires"]:
                self._json(400, {"success": False, "error": "This verification link expired. Please request a new one."})
                return
            try:
                sid, client_secret = start_email_link(record["access_token"], record["email"])
            except Exception as e:
                print("Email link resend failed:", e, flush=True)
                self._json(500, {"success": False, "error": "Could not resend the link. Please try again."})
                return
            with PENDING_LOCK:
                record.update({"sid": sid, "client_secret": client_secret, "expires": time.time() + PENDING_TTL})
            self._json(200, {"success": True, "message": f"Verification link resent to {mask_email(record['email'])}."})
            return

        # 4. Standard Registration / Sync
        try:
            username = req_data.get("username", "").strip()
            if username.startswith("@"): username = username[1:]
            if ":" in username: username = username.split(":")[0]
            password = req_data.get("password", "")
            email = req_data.get("email", "").strip()
            token = req_data.get("token", "").strip()

            if email and (email.count("@") != 1 or any(c in email for c in "\r\n <>,;")):
                self._json(400, {"success": False, "error": "Please enter a valid email address."})
                return

            try:
                resp_data = matrix_call("/register", {
                    "username": username, "password": password,
                    "auth": {"type": "m.login.registration_token", "token": token},
                })
            except urllib.error.HTTPError as m_err:
                try:
                    err_data = json.loads(m_err.read().decode("utf-8"))
                except Exception:
                    err_data = {}
                if err_data.get("errcode") == "M_USER_IN_USE":
                    # Never fall through: doing so would overwrite an existing
                    # account's recovery email and Audiobookshelf password, which
                    # is an account takeover for anyone with an invite code.
                    self._json(409, {"success": False, "error": "That username is already taken."})
                else:
                    self._json(400, {"success": False, "error": err_data.get("error", "Registration rejected by Matrix homeserver.")})
                return

            user_id = resp_data.get("user_id", "@" + username + ":" + SERVER_NAME)
            access_token = resp_data.get("access_token", "")

            if not provision_audiobookshelf_user(username, password, email):
                print(f"Warning: Audiobookshelf provisioning failed for {username}", flush=True)

            # Link the recovery address as a verified 3PID. continuwuity emails
            # the link itself; the account exists already, so a user who never
            # clicks it still has a working login.
            pending_id = None
            masked = None
            if email and access_token:
                try:
                    sid, client_secret = start_email_link(access_token, email)
                except urllib.error.HTTPError as e:
                    print("Email link request failed:", e.code, matrix_errcode(e), flush=True)
                except Exception as e:
                    print("Email link request error:", e, flush=True)
                else:
                    prune_pending()
                    pending_id = secrets.token_urlsafe(18)
                    with PENDING_LOCK:
                        LINK_PENDING[pending_id] = {
                            "sid": sid, "client_secret": client_secret,
                            "access_token": access_token, "username": username,
                            "email": email, "expires": time.time() + PENDING_TTL,
                        }
                    masked = mask_email(email)

            self._json(200, {
                "success": True,
                "user_id": user_id,
                "email_pending": pending_id is not None,
                "pending_id": pending_id,
                "masked_email": masked,
            })

        except urllib.error.HTTPError as e:
            try:
                err_json = json.loads(e.read().decode("utf-8"))
                err_msg = err_json.get("error", "Registration rejected by Matrix homeserver.")
            except Exception:
                err_msg = f"Homeserver error: {e.code}"

            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"success": False, "error": err_msg}).encode("utf-8"))

        except Exception as e:
            print("Registration error:", e, flush=True)
            self._json(500, {"success": False, "error": "Internal error. Please contact the admin."})

if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", ${toString registerPort}), RegisterHandler)
    server.serve_forever()
'';
in
{
  # Both secrets are read by the portal, which runs as the continuwuity user, so
  # each one needs its own sops key and that user as owner.
  sops.secrets.gmail_address_website = {
    key = "gmail_address_website";
    owner = "continuwuity";
    mode = "0400";
  };

  sops.secrets.gmail_code_website = {
    key = "gmail_code_website";
    owner = "continuwuity";
    mode = "0400";
  };

  systemd.services.matrix-registration-portal = {
    description = "Invite-Only Matrix and Audiobooks Web Registration & Recovery Portal";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" "continuwuity.service" "audiobookshelf.service" "sops-install-secrets.service" ];
    serviceConfig = {
      ExecStart = "${serverScript}/bin/matrix-register-server";
      Restart = "always";
      RestartSec = 3;
      User = "continuwuity";
      SupplementaryGroups = [ "audiobookshelf" ];
      ReadWritePaths = [ "/var/lib/continuwuity" "/var/lib/audiobookshelf" ];
    };
  };

  services.nginx.virtualHosts."register.moonburst.net" = {
    listen = [ { addr = "0.0.0.0"; port = 80; } { addr = "[::]"; port = 80; } ];
          locations = {
      # Every write path on this app is a token guess, a login or a mail send.
      "~* ^/api/" = {
        proxyPass = "http://127.0.0.1:${toString registerPort}";
        proxyWebsockets = true;
        extraConfig = ''
          limit_req zone=portal burst=10 nodelay;
        '';
      };
              "/" = {
          proxyPass = "http://127.0.0.1:${toString registerPort}";
          proxyWebsockets = true;
          extraConfig = ''
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains; preload" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header X-Frame-Options "SAMEORIGIN" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
          '';
        };
      };
    };

  services.nginx.virtualHosts."moonburst.net".locations."~* ^/(register|api)" = {
    proxyPass = "http://127.0.0.1:${toString registerPort}";
    proxyWebsockets = true;
    extraConfig = ''
      limit_req zone=portal burst=10 nodelay;
      add_header X-Content-Type-Options "nosniff" always;
      add_header X-Frame-Options "SAMEORIGIN" always;
      add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    '';
  };
}
