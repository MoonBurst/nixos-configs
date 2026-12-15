{ config, pkgs, lib, unstablePkgs, ... }:

let
  homepage = import ./homepage.nix { inherit pkgs; };

  defaultListen = [
    { addr = "0.0.0.0"; port = 80; }
    { addr = "[::]"; port = 80; }
  ];

  commonNginxHeaders = ''
    add_header Strict-Transport-Security "max-age=63072000; includeSubDomains; preload" always;
    access_log off;
    log_not_found off;
  '';

  # Baseline browser hardening for the HTML documents. These sit on the
  # locations rather than the servers: an nginx `add_header` in a location
  # replaces the server's set entirely, so a server-level copy would silently
  # vanish on exactly the pages that matter (and gixy fails the build over it).
  baselineHeaders = ''
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
  '';

  matrixProxyConfig = ''
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
    proxy_pass_header Authorization;
    proxy_pass_header Content-Type;
    proxy_read_timeout 600s;
    proxy_send_timeout 600s;
  '';

  # Custom Moon Burst Theme for Sable
  customSableCss = pkgs.writeText "custom-sable.css" ''
    /* =========================================================================
       MOON BURST SIGNATURE THEME FOR SABLE
       Obsidian Dark: #0F0F0F | Navy Card: #12131c | Royal Blue: #003399 | Neon Yellow: #F7F700
       ========================================================================= */

    :root, html, body, [data-theme], [data-theme="dark"], [data-theme="light"] {
      --bg-canvas: #0F0F0F !important;
      --bg-surface: #12131c !important;
      --bg-surface-variant: #1a1b28 !important;
      --color-primary: #F7F700 !important;
      --color-primary-hover: #ffff33 !important;
      --color-primary-active: #dcdc00 !important;
      --color-on-primary: #0F0F0F !important;
      --text-primary: #F7F700 !important;
      --text-secondary: #FABD2F !important;
      --border-color: #003399 !important;
      --accent-color: #F7F700 !important;
      background-color: #0F0F0F !important;
      background-image: none !important;
    }

    body {
      background-color: #0F0F0F !important;
      color: #F7F700 !important;
    }

    /* Login Card */
    #root > div, form, .login-form, [class*="AuthCard"], [class*="loginCard"] {
      background-color: #12131c !important;
      border-radius: 8px !important;
      color: #F7F700 !important;
    }

    /* Box Shadow on Main Form Card */
    form, [class*="AuthCard"] {
      box-shadow: 0 0 0 5px #003399 !important;
      padding: 2rem !important;
    }

    /* All Input Fields */
    input[type="text"], input[type="password"], input[type="email"], select {
      background-color: #0F0F0F !important;
      color: #F7F700 !important;
      border-radius: 8px !important;
      border: none !important;
      box-shadow: 0 0 0 4px #003399 !important;
      outline: none !important;
      transition: box-shadow 0.15s ease-in-out !important;
    }

    input:focus, select:focus {
      box-shadow: 0 0 0 4px #F7F700, 0 0 20px 5px rgba(247, 247, 0, 0.7) !important;
      color: #F7F700 !important;
    }

    /* Login & Submit Buttons */
    button[type="submit"], button.btn-primary, [class*="Button_primary"], [class*="Button_contained"] {
      background-color: #0F0F0F !important;
      color: #F7F700 !important;
      box-shadow: 0 0 0 5px #003399 !important;
      border-radius: 8px !important;
      border: none !important;
      font-weight: bold !important;
      cursor: pointer !important;
      transition: box-shadow 0.15s ease-in-out, transform 0.15s ease-in-out !important;
    }

    button[type="submit"]:hover, button[type="submit"]:focus,
    button.btn-primary:hover, button.btn-primary:focus {
      box-shadow: 0 0 0 5px #F7F700, 0 0 25px 6px rgba(247, 247, 0, 0.75) !important;
      color: #F7F700 !important;
      transform: scale(1.02) !important;
    }

    /* Toggle Switch (Sliding Sync) */
    input[type="checkbox"]:checked, [class*="Switch_checked"] {
      background-color: #003399 !important;
      border-color: #F7F700 !important;
    }

    /* Links */
    a, [class*="link"] {
      color: #FABD2F !important;
      transition: color 0.15s ease-in-out !important;
    }
    a:hover, [class*="link"]:hover {
      color: #F7F700 !important;
      text-shadow: 0 0 8px rgba(247, 247, 0, 0.5) !important;
    }

    /* Hide unwanted SSO and divider elements */
    [class*="ControlDivider"], .login__sso, .login__divider, .register__sso, [class*="login__sso"], [class*="login__divider"] {
      display: none !important;
      visibility: hidden !important;
      height: 0 !important;
      margin: 0 !important;
    }

    /* In-App Sidebar & Room Navigation */
    nav, aside, [class*="Sidebar"], [class*="Navigation"] {
      background-color: #12131c !important;
      border-right: 2px solid #003399 !important;
    }

    header, [class*="Header"], [class*="RoomHeader"] {
      background-color: #12131c !important;
      border-bottom: 2px solid #003399 !important;
    }
  '';

  # Auth-page polish, kept out of the inline sub_filter body so nginx quoting
  # stays sane and the script can be read on its own.
  customSableJs = pkgs.writeText "custom-sable.js" ''
    (function () {
      "use strict";
      if (window.__moonburstTheme) return;
      window.__moonburstTheme = true;

      var PORTAL = "https://moonburst.net/register";
      var AUTH_UI = "form, [class*='AuthCard'], [class*='loginCard'], [class*='Login'], [class*='Register']";

      function redirectAway() {
        if (window.location.pathname.indexOf("/register") === 0) {
          window.location.replace(PORTAL);
          return true;
        }
        return false;
      }

      if (redirectAway()) return;

      if (window.navigator && "serviceWorker" in navigator) {
        navigator.serviceWorker.getRegistrations().then(function (regs) {
          regs.forEach(function (reg) { reg.unregister(); });
        });
      }

      function authScreen() {
        return document.querySelector(AUTH_UI);
      }

      function hide(el) {
        if (el && el.style.display !== "none") {
          el.style.setProperty("display", "none", "important");
        }
      }

      function sweep(root) {
        var auth = authScreen();
        if (!auth || !root.querySelectorAll) return;

        auth.querySelectorAll("button, a, p, h4, div, span").forEach(function (el) {
          if (el.childElementCount > 4) return;
          var text = (el.textContent || "").trim();
          if (!text || text.length > 60) return;
          var drop =
            text.indexOf("Single sign-on") !== -1 ||
            text.indexOf("Could not register") !== -1 ||
            text.indexOf("Continue with ") === 0 ||
            text === "OR";
          if (drop) hide(el.closest("button, a, div, section") || el);
        });

        if (!document.getElementById("moonburst-recovery")) {
          var box = document.createElement("div");
          box.id = "moonburst-recovery";
          box.style.cssText = "text-align:center;margin-top:10px;";
          var link = document.createElement("a");
          link.href = PORTAL + "?tab=recovery";
          link.style.cssText = "color:#FABD2F;font-size:13px;text-decoration:none;";
          link.textContent = "Forgot Password? Recover Account";
          box.appendChild(link);
          auth.parentNode.appendChild(box);
        }
      }

      var scheduled = false;
      function schedule() {
        if (scheduled) return;
        scheduled = true;
        window.requestAnimationFrame(function () {
          scheduled = false;
          sweep(document);
        });
      }

      new MutationObserver(schedule).observe(document.documentElement, {
        childList: true,
        subtree: true
      });
      schedule();

      window.addEventListener("popstate", function () {
        redirectAway();
        schedule();
      });
      ["pushState", "replaceState"].forEach(function (name) {
        var original = history[name];
        history[name] = function () {
          var out = original.apply(this, arguments);
          redirectAway();
          schedule();
          return out;
        };
      });
    })();
  '';

in
{
  sops.secrets."cloudflare_token" = { owner = "continuwuity"; };

  environment.systemPackages = [ unstablePkgs.cloudflared ];

  # Everything arrives through cloudflared on 127.0.0.1, so $remote_addr is the
  # tunnel, not the visitor. Without real_ip every client would share one
  # limit_req bucket and a single attacker would lock everyone out.
  services.nginx.appendHttpConfig = ''
    set_real_ip_from 127.0.0.1;
    set_real_ip_from ::1;
    real_ip_header CF-Connecting-IP;

    # auth: password logins and reset/validation mail requests.
    # portal: the register/recovery endpoints on the sign-up app.
    limit_req_zone $binary_remote_addr zone=auth:10m rate=12r/m;
    limit_req_zone $binary_remote_addr zone=portal:10m rate=20r/m;
    limit_req_status 429;
  '';

  services.nginx.virtualHosts."_" = {
  listen = [
    {
      addr = "0.0.0.0";
      port = 80;
      extraParameters = [ "default_server" ];
    }
    {
      addr = "[::]";
      port = 80;
      extraParameters = [ "default_server" ];
    }
  ];

  extraConfig = ''
    return 444;
  '';
};


  services.nginx.virtualHosts."moonburst.net" = {
    listen = defaultListen;
    serverAliases = [ "www.moonburst.net" ];

    extraConfig = ''
      # Keep in step with continuwuity's global.max_request_size (800 MB).
      client_max_body_size 800M;
      ${commonNginxHeaders}
    '';

    locations = {
      "= /.well-known/matrix/server".extraConfig = ''
        add_header Content-Type application/json;
        add_header Access-Control-Allow-Origin *;
        return 200 '{"m.server":"moonburst.net:443"}';
      '';
      "= /.well-known/matrix/client".extraConfig = ''
        add_header Content-Type application/json;
        add_header Access-Control-Allow-Origin *;
        # No rtc_foci: never advertise someone else's LiveKit focus to clients.
        return 200 '{"m.homeserver":{"base_url":"https://moonburst.net"}}';
      '';

      "= /.well-known/matrix/support".extraConfig = ''
        add_header Content-Type application/json;
        add_header Access-Control-Allow-Origin *;
        return 200 '{"contacts":[{"matrix_id":"@moonburst:moonburst.net","email":"admin@moonburst.net","role":"m.role.admin"}]}';
      '';

      "= /.well-known/security.txt".extraConfig = ''
        add_header Content-Type "text/plain; charset=utf-8";
        return 200 "Contact: mailto:admin@moonburst.net\nExpires: 2027-12-31T23:59:59Z\nPreferred-Languages: en\n";
      '';
      "= /security.txt".extraConfig = ''
        return 301 /.well-known/security.txt;
      '';

      # Strip SSO from login endpoint
      "~* ^/_matrix/client/(v3|r0)/login$" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = ''
          limit_req zone=auth burst=6 nodelay;
          ${matrixProxyConfig}
          if ($request_method = GET) {
            add_header Content-Type application/json;
            add_header Access-Control-Allow-Origin *;
            add_header Access-Control-Allow-Methods "GET, POST, OPTIONS";
            add_header Access-Control-Allow-Headers "*";
            return 200 '{"flows":[{"type":"m.login.password"}]}';
          }
        '';
      };

      # Strip SSO from register endpoint
      "~* ^/_matrix/client/(v3|r0)/register$" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = ''
          limit_req zone=portal burst=5 nodelay;
          ${matrixProxyConfig}
          if ($request_method = GET) {
            add_header Content-Type application/json;
            add_header Access-Control-Allow-Origin *;
            add_header Access-Control-Allow-Methods "GET, POST, OPTIONS";
            add_header Access-Control-Allow-Headers "*";
            # Only the flow the homeserver actually enforces: advertising
            # m.login.dummy sent clients into a registration that cannot succeed.
            return 200 '{"flows":[{"stages":["m.login.registration_token"]}]}';
          }
        '';
      };

      # continuwuity hands out a 3PID email session with no auth at all, so an
      # anonymous caller can make the homeserver post validation mail to any
      # address. Demand a bearer token at the edge; the portal talks to
      # 127.0.0.1:6167 directly and always sends the user's own token.
      "~* ^/_matrix/client/(v3|r0)/account/3pid/email/requestToken$" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = ''
          # CORS preflight carries no Authorization header, so answer it here
          # rather than rejecting it; only the real POST is gated.
          if ($request_method = OPTIONS) {
            add_header Access-Control-Allow-Origin *;
            add_header Access-Control-Allow-Methods "GET, POST, PUT, DELETE, OPTIONS";
            add_header Access-Control-Allow-Headers "Authorization, Content-Type";
            add_header Access-Control-Max-Age 86400;
            add_header Content-Type text/plain;
            return 204;
          }
          if ($http_authorization = "") {
            add_header Content-Type application/json;
            add_header Access-Control-Allow-Origin *;
            return 401 '{"errcode":"M_MISSING_TOKEN","error":"Authentication required."}';
          }
          # Each accepted call sends mail, so cap it per client.
          limit_req zone=auth burst=5 nodelay;
          ${matrixProxyConfig}
        '';
      };

      # continuwuity's built-in pages: email validation links and the
      # self-service password reset form live here.
      "/_continuwuity/" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = ''
          ${matrixProxyConfig}
          proxy_buffering off;
        '';
      };

      "/_matrix/media" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = ''
          ${matrixProxyConfig}
          proxy_buffering off;
        '';
      };

      "/_matrix" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = matrixProxyConfig;
      };

      "/" = {
        root = homepage;
        extraConfig = baselineHeaders;
      };
    };
  };

  services.nginx.virtualHosts."matrix.moonburst.net" = {
    listen = defaultListen;

    extraConfig = ''
      client_max_body_size 10G;
      ${commonNginxHeaders}
      add_header Cache-Control "no-store, no-cache, must-revalidate, max-age=0" always;
    '';

    locations = {
      # Serve custom Moon Burst theme
      "= /custom-sable.js" = {
        alias = "${customSableJs}";
        extraConfig = ''
          default_type application/javascript;
          add_header Cache-Control "no-store, no-cache, must-revalidate, max-age=0" always;
        '';
      };

      "= /custom-sable.css" = {
        alias = "${customSableCss}";
        extraConfig = ''
          default_type text/css;
          add_header Cache-Control "no-store, no-cache, must-revalidate, max-age=0" always;
        '';
      };

      "~* ^/register" = {
        extraConfig = ''
          return 302 https://moonburst.net/register;
        '';
      };

      # Sable registers /service-worker.js during start-up and gives up on the
      # whole app when that fetch fails, so serve the real one. no-store keeps
      # a stale worker from pinning an old app shell; /sw.js is not fetched by
      # the app (upstream answers it with the SPA HTML) and stays blocked.
      "= /service-worker.js" = {
        extraConfig = ''
          resolver 1.1.1.1;
          set $sable_upstream app.sable.moe;
          proxy_pass https://$sable_upstream;
          proxy_set_header Host $sable_upstream;
          proxy_ssl_server_name on;
          proxy_hide_header Cache-Control;
          add_header Cache-Control "no-store, must-revalidate" always;
        '';
      };

      "~* ^/sw\\.js" = {
        extraConfig = ''
          return 404;
        '';
      };

      "= /config.json".extraConfig = ''
        default_type application/json;
        add_header Access-Control-Allow-Origin *;
        add_header Cache-Control "no-store, no-cache, must-revalidate, max-age=0" always;
        return 200 '${builtins.toJSON {
          defaultHomeserver = 0;
          homeserverList = [
            "moonburst.net"
          ];
        }}';
      '';

              "/" = {
          extraConfig = ''
            ${baselineHeaders}
            # Restated here because a location-level add_header would otherwise
            # drop the server's Cache-Control (gixy rejects that shadowing).
            add_header Cache-Control "no-store, no-cache, must-revalidate, max-age=0" always;
            resolver 1.1.1.1;
          set $sable_upstream app.sable.moe;
          proxy_pass https://$sable_upstream;
          proxy_set_header Host $sable_upstream;
          proxy_ssl_server_name on;

          proxy_hide_header Content-Security-Policy;
          proxy_set_header Accept-Encoding "";
          sub_filter_once off;
                      sub_filter '</head>' '<link rel="stylesheet" href="/custom-sable.css?v=2026_moonburst"><script src="/custom-sable.js?v=20261212"></script></head>';
          '';
        proxyWebsockets = true;
      };
    };
  };

  systemd.services.cloudflared-tunnel = {
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      EnvironmentFile = config.sops.secrets.cloudflare_token.path;

      ExecStart = lib.mkForce ''
        ${unstablePkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate --loglevel warn run \
          --protocol quic \
          --origin-server-name moonburst.net
      '';
      Restart = "always";
      RestartSec = "5s";
      User = "continuwuity";
    };
  };

}
