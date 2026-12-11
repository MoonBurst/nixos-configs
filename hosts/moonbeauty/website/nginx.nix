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

in
{
  sops.secrets."cloudflare_token" = { owner = "continuwuity"; };

  environment.systemPackages = [ unstablePkgs.cloudflared ];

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
      "~* ^/_matrix/client/(v3|r0)/login" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = ''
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
      "~* ^/_matrix/client/(v3|r0)/register" = {
        proxyPass = "http://127.0.0.1:6167";
        proxyWebsockets = true;
        extraConfig = ''
          ${matrixProxyConfig}
          if ($request_method = GET) {
            add_header Content-Type application/json;
            add_header Access-Control-Allow-Origin *;
            add_header Access-Control-Allow-Methods "GET, POST, OPTIONS";
            add_header Access-Control-Allow-Headers "*";
            return 200 '{"flows":[{"stages":["m.login.dummy"]}]}';
          }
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

      "~* ^/(sw\\.js|service-worker\\.js)" = {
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
          resolver 1.1.1.1;
          set $sable_upstream app.sable.moe;
          proxy_pass https://$sable_upstream;
          proxy_set_header Host $sable_upstream;
          proxy_ssl_server_name on;

          proxy_hide_header Content-Security-Policy;
          proxy_set_header Accept-Encoding "";
          sub_filter_once off;
          sub_filter '</head>' '<link rel="stylesheet" href="/custom-sable.css?v=2026_moonburst"><script>(function(){if("serviceWorker" in navigator){navigator.serviceWorker.getRegistrations().then(function(regs){for(var r of regs)r.unregister();});}function chk(){if(window.location.pathname.indexOf("/register")!==-1){window.location.href="https://moonburst.net/register";}}window.addEventListener("popstate",chk);var p=history.pushState;history.pushState=function(){p.apply(this,arguments);chk();};var rep=history.replaceState;history.replaceState=function(){rep.apply(this,arguments);chk();};document.addEventListener("click",function(e){var t=e.target.closest("a, button, span, div");if(t){var txt=(t.innerText||t.textContent||"").trim().toLowerCase();if(txt==="register"||txt.indexOf("account? register")!==-1){e.preventDefault();e.stopPropagation();window.location.href="https://moonburst.net/register";}}},true);function purgeSSO(){chk();document.querySelectorAll("button, div, span, p, h4").forEach(function(el){var txt=(el.innerText||el.textContent||"").trim();if(txt.indexOf("Single sign-on")!==-1||txt.indexOf("Could not register")!==-1){var b1=el.closest("div")||el;if(b1)b1.remove();}if(txt.indexOf("Continue with ")===0){var b2=el.closest("button")||el;if(b2)b2.remove();}if(txt==="OR"){var b3=el.closest("div")||el;if(b3)b3.remove();}if((txt==="Register"||txt.indexOf("account? Register")!==-1)&&!document.getElementById("sable-recover-link")){var rec=document.createElement("div");rec.id="sable-recover-link";rec.style="text-align:center;margin-top:10px;";var a=document.createElement("a");a.href="https://moonburst.net/register?tab=recovery";a.style="color:#FABD2F;font-size:13px;text-decoration:none;";a.textContent="Forgot Password? Recover Account →";rec.appendChild(a);el.parentNode.appendChild(rec);}});}setInterval(purgeSSO,25);purgeSSO();})();</script></head>';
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
