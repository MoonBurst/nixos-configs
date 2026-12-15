{ config, pkgs, lib, ... }:

let
  approverScript = pkgs.writeScriptBin "share-approver" ''#!${pkgs.python3}/bin/python3
import os
import sys
import json
import time
import uuid
import threading
import subprocess
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import parse_qs, urlparse

HOST = "0.0.0.0"
PORT = 8088

PENDING = {}
APPROVED_TOKENS = {}
REQUESTS_BY_IP = {}
LOCK = threading.Lock()

MAX_BODY_BYTES = 16 * 1024
APPROVAL_COOLDOWN = 20
MAX_PENDING = 20
ALLOWED_ORIGIN = "https://share.moonburst.net"

def cleanup_tokens():
    now = time.time()
    with LOCK:
        for t in [t for t, exp in APPROVED_TOKENS.items() if now > exp]:
            del APPROVED_TOKENS[t]
        for r in [r for r, info in PENDING.items() if now - info.get("created", now) > 3600]:
            del PENDING[r]
        for ip in [ip for ip, ts in REQUESTS_BY_IP.items() if now - ts > APPROVAL_COOLDOWN]:
            del REQUESTS_BY_IP[ip]

def handle_desktop_notification(req_id, size_str, filename, reason_str, expiry_str, ip_str):
    summary = f"🔔 Large Upload Request ({size_str})"
    body = f"From: {reason_str}\nFile: {filename}\nRequested Expiration: {expiry_str}\nIP: {ip_str}\nAllow upload up to 10 GB?"
    
    cmd = [
        "${pkgs.libnotify}/bin/notify-send",
        "-a", "Share Drop",
        "-i", "folder-download",
        "-u", "critical",
        summary, body,
        "--action=approve=Approve",
        "--action=deny=Deny"
    ]
    
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        action = proc.stdout.strip()
        
        with LOCK:
            if action == "approve":
                token = str(uuid.uuid4())
                APPROVED_TOKENS[token] = time.time() + 86400
                PENDING[req_id] = {"status": "approved", "token": token, "created": time.time()}
            else:
                PENDING[req_id] = {"status": "denied", "created": time.time()}
    except Exception:
        with LOCK:
            PENDING[req_id] = {"status": "timeout", "created": time.time()}

class RequestHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def do_OPTIONS(self):
        self.send_response(200)
        self.send_header("Access-Control-Allow-Origin", ALLOWED_ORIGIN)
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "*")
        self.end_headers()

    def do_POST(self):
        cleanup_tokens()
        parsed = urlparse(self.path)
        
        if parsed.path == "/request-approval":
            try:
                length = int(self.headers.get("Content-Length", 0))
            except (TypeError, ValueError):
                length = 0
            if length > MAX_BODY_BYTES:
                self.send_error(413, "Payload too large")
                return
            raw_body = self.rfile.read(length).decode("utf-8", "replace")
            try:
                data = json.loads(raw_body)
            except Exception:
                data = {}
            if not isinstance(data, dict):
                data = {}

            size_str = str(data.get("size", "Unknown Size"))[:64]
            filename = str(data.get("filename", "Unknown File")).replace("\n", " ").replace("\r", " ")[:120]
            reason_str = str(data.get("reason", "No reason provided")).replace("\n", " ").replace("\r", " ")[:200]
            expiry_str = str(data.get("expiry", "24 Hours"))[:40]
            # nginx appends the real peer to X-Forwarded-For, so the last entry
            # is the trustworthy one; the first is client-controlled.
            ip_str = self.headers.get("X-Forwarded-For", self.client_address[0]).split(",")[-1].strip()

            req_id = str(uuid.uuid4())
            now = time.time()
            with LOCK:
                too_soon = now - REQUESTS_BY_IP.get(ip_str, 0) < APPROVAL_COOLDOWN
                too_many = len(PENDING) >= MAX_PENDING
                if not too_soon and not too_many:
                    REQUESTS_BY_IP[ip_str] = now
                    PENDING[req_id] = {"status": "pending", "created": now}

            if too_soon or too_many:
                self.send_response(429)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps({"error": "Too many approval requests. Please wait a moment."}).encode())
                return

            t = threading.Thread(target=handle_desktop_notification, args=(req_id, size_str, filename, reason_str, expiry_str, ip_str))
            t.daemon = True
            t.start()

            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"request_id": req_id}).encode())
        else:
            self.send_response(404)
            self.end_headers()

    def do_GET(self):
        cleanup_tokens()
        parsed = urlparse(self.path)
        
        if parsed.path == "/check-approval":
            params = parse_qs(parsed.query)
            req_id = params.get("id", [""])[0]
            
            with LOCK:
                res = PENDING.get(req_id, {"status": "not_found"})

            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(res).encode())

        elif parsed.path == "/verify-auth":
            try:
                upload_bytes = int(self.headers.get("X-Upload-Size", 0))
            except Exception:
                upload_bytes = 0

            # Public limit 50MB
            if upload_bytes <= 52428800:
                self.send_response(200)
                self.end_headers()
                return

            header_token = self.headers.get("X-Approval-Token", "").strip()
            with LOCK:
                if header_token and (header_token in APPROVED_TOKENS):
                    if time.time() < APPROVED_TOKENS[header_token]:
                        self.send_response(200)
                        self.end_headers()
                        return

            self.send_response(403)
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

if __name__ == "__main__":
    # Multi-threaded server prevents any request queue deadlocks
    server = ThreadingHTTPServer((HOST, PORT), RequestHandler)
    server.serve_forever()
  '';
in
{
  # Runs on moonbeauty so notify-send can show the approval prompt on the
  # desktop. Only the wired LAN interface opens this port for childsol.
  networking.firewall.interfaces.enp34s0.allowedTCPPorts = [ 8088 ];

  systemd.services.share-approver = {
    description = "Interactive Desktop Approval Daemon for Large File Uploads";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      User = "moonburst";
      Group = "users";
      Environment = [
        "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus"
        "XDG_RUNTIME_DIR=/run/user/1000"
      ];
      ExecStart = "${approverScript}/bin/share-approver";
      Restart = "always";
      RestartSec = 3;
    };
  };
}
