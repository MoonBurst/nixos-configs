(function () {
  "use strict";
  if (window.__moonburstCustom) return;
  window.__moonburstCustom = true;

  var API = "https://moonburst.net";
  var PORTAL = API + "/register";
  var IS_WEB = window.location.hostname === "matrix.moonburst.net" ||
    window.location.hostname === "moonburst.net" ||
    window.location.hostname === "register.moonburst.net";

  function redirectAway() {
    if (!IS_WEB) return false;
    if (window.location.pathname.indexOf("/register") === 0) {
      window.location.replace(PORTAL);
      return true;
    }
    return false;
  }

  if (redirectAway()) return;

  if (IS_WEB && navigator && "serviceWorker" in navigator) {
    try {
      navigator.serviceWorker.getRegistrations().then(function (regs) {
        regs.forEach(function (reg) {
          reg.unregister().catch(function () {});
        });
      }).catch(function () {});
    } catch (error) {}
  }

  if (IS_WEB) {
    window.addEventListener("popstate", function () { redirectAway(); scheduleSweep(); });
    var pushState = history.pushState;
    var replaceState = history.replaceState;
    history.pushState = function () {
      var result = pushState.apply(history, arguments);
      redirectAway();
      scheduleSweep();
      return result;
    };
    history.replaceState = function () {
      var result = replaceState.apply(history, arguments);
      redirectAway();
      scheduleSweep();
      return result;
    };
  }

  var STYLE = [
    ".mb-overlay{position:fixed;inset:0;z-index:2147483000;display:flex;align-items:center;justify-content:center;padding:16px;background:rgba(0,0,0,.68);backdrop-filter:blur(2px);pointer-events:auto;}",
    ".mb-dialog{position:relative;box-sizing:border-box;width:min(440px,100%);max-height:90vh;overflow:auto;padding:24px;border-radius:10px;background:#12131c;color:#f7f700;box-shadow:0 0 0 4px #003399,0 18px 50px rgba(0,0,0,.55);font-family:system-ui,-apple-system,sans-serif;pointer-events:auto;}",
    ".mb-dialog *{box-sizing:border-box;}",
    ".mb-dialog h2{margin:0 32px 12px 0;font-size:1.25rem;line-height:1.3;}",
    ".mb-close{position:absolute;top:12px;right:12px;width:32px;height:32px;border:0;border-radius:6px;background:transparent;color:#fabd2f;font-size:24px;line-height:1;cursor:pointer;}",
    ".mb-close:hover,.mb-close:focus{color:#f7f700;background:rgba(255,255,255,.08);}",
    ".mb-form{display:flex;flex-direction:column;gap:8px;}",
    ".mb-note{margin:0 0 4px;color:#d7d7a8;font-size:13px;line-height:1.45;}",
    ".mb-label{margin-top:4px;font-size:13px;font-weight:700;}",
    ".mb-input{width:100%;height:42px;padding:0 12px;border:2px solid #003399;border-radius:7px;background:#0f0f0f;color:#f7f700;font:inherit;font-size:15px;outline:none;}",
    ".mb-input:focus{border-color:#f7f700;box-shadow:0 0 12px rgba(247,247,0,.35);}",
    ".mb-actions{display:flex;gap:8px;flex-wrap:wrap;margin-top:6px;}",
    ".mb-btn{appearance:none;border:0;border-radius:7px;padding:10px 16px;background:#003399;color:#f7f700;font:inherit;font-weight:700;cursor:pointer;box-shadow:0 0 0 2px #003399;}",
    ".mb-btn:hover,.mb-btn:focus{box-shadow:0 0 0 2px #f7f700;}",
    ".mb-btn:disabled{opacity:.55;cursor:default;}",
    ".mb-btn-secondary{background:#0f0f0f;color:#fabd2f;box-shadow:0 0 0 2px #003399;}",
    ".mb-msg{min-height:20px;margin-top:6px;font-size:13px;line-height:1.4;word-break:break-word;}",
    ".mb-msg.mb-error{color:#ff8b8b;}",
    ".mb-msg.mb-ok{color:#7ee787;}",
    ".mb-hidden{display:none !important;}",
    ".mb-auth-recovery{display:flex;justify-content:center;margin-top:8px;}",
    ".mb-link-btn{appearance:none;border:0;background:transparent;color:#fabd2f;font:inherit;font-size:13px;text-decoration:underline;text-underline-offset:2px;cursor:pointer;padding:6px;}",
    ".mb-link-btn:hover,.mb-link-btn:focus{color:#f7f700;}",
    ".mb-settings-card{margin:12px 0;padding:16px;border-radius:10px;background:var(--surface-container,#12131c);color:var(--surface-on-container,#f7f700);border:1px solid var(--surface-container-line,#003399);}",
    ".mb-settings-card h2{margin:0 0 6px;font-size:1rem;color:var(--sec-main,#f7f700);}",
    ".mb-settings-card .mb-note{margin:0 0 12px;color:inherit;opacity:.78;}"
  ].join("");

  function injectStyle() {
    if (document.getElementById("moonburst-dialog-style")) return;
    var style = document.createElement("style");
    style.id = "moonburst-dialog-style";
    style.textContent = STYLE;
    document.head.appendChild(style);
  }

  function api(path, payload) {
    return fetch(API + path, {
      method: "POST",
      headers: {"Content-Type": "application/json"},
      body: JSON.stringify(payload || {})
    }).then(function (res) {
      return res.json().catch(function () { return {}; }).then(function (data) {
        if (!res.ok || data.success === false) {
          throw new Error((data && data.error) || "Request failed. Please try again.");
        }
        return data;
      });
    }).catch(function (error) {
      if (error && error.message) throw error;
      throw new Error("Could not reach the account service.");
    });
  }

  var activeOverlay = null;

  function onEscape(event) {
    if (event.key === "Escape") closeDialog();
  }

  function closeDialog() {
    if (activeOverlay) {
      activeOverlay.remove();
      activeOverlay = null;
      document.removeEventListener("keydown", onEscape);
    }
  }

  function openDialog(title, bodyHtml, setup) {
    closeDialog();
    injectStyle();
    var overlay = document.createElement("div");
    overlay.id = "moonburst-dialog";
    overlay.className = "mb-overlay";
    overlay.innerHTML =
      '<div class="mb-dialog" role="dialog" aria-modal="true" aria-labelledby="mb-dialog-title">' +
        '<button type="button" class="mb-close" aria-label="Close">&times;</button>' +
        '<h2 id="mb-dialog-title"></h2>' +
        '<div class="mb-body"></div>' +
      '</div>';
    overlay.querySelector("#mb-dialog-title").textContent = title;
    overlay.querySelector(".mb-body").innerHTML = bodyHtml;
    var host = document.querySelector(".dialog-content-settings") ||
      document.querySelector(".dialog-content") || document.body;
    host.appendChild(overlay);
    activeOverlay = overlay;
    overlay.addEventListener("mousedown", function (event) {
      if (event.target === overlay) closeDialog();
    });
    overlay.querySelector(".mb-close").addEventListener("click", closeDialog);
    document.addEventListener("keydown", onEscape);
    var firstInput = overlay.querySelector("input");
    if (firstInput) firstInput.focus();
    setup(overlay);
  }

  function setMessage(el, text, kind) {
    el.textContent = text || "";
    el.className = "mb-msg" + (kind ? " mb-" + kind : "");
  }

  function openRecoveryDialog() {
    var html =
      '<form class="mb-form" id="mb-recovery-form">' +
        '<p class="mb-note">Reset your Matrix password with a code sent to the recovery email on your account. No browser needed.</p>' +
        '<label class="mb-label" for="mb-rec-user">Matrix username</label>' +
        '<input class="mb-input" id="mb-rec-user" type="text" autocomplete="username" placeholder="moonburst or @moonburst:moonburst.net" required>' +
        '<div class="mb-actions">' +
          '<button type="button" class="mb-btn mb-btn-secondary" id="mb-rec-send">Send code</button>' +
        '</div>' +
        '<div id="mb-rec-step2" class="mb-hidden">' +
          '<label class="mb-label" for="mb-rec-code">Code from email</label>' +
          '<input class="mb-input" id="mb-rec-code" type="text" inputmode="numeric" autocomplete="one-time-code" placeholder="6-digit code">' +
          '<label class="mb-label" for="mb-rec-pw">New password</label>' +
          '<input class="mb-input" id="mb-rec-pw" type="password" autocomplete="new-password" placeholder="At least 8 characters, no spaces">' +
          '<label class="mb-label" for="mb-rec-pw2">Repeat new password</label>' +
          '<input class="mb-input" id="mb-rec-pw2" type="password" autocomplete="new-password" placeholder="Repeat new password">' +
          '<div class="mb-actions">' +
            '<button type="submit" class="mb-btn" id="mb-rec-submit">Reset password</button>' +
          '</div>' +
        '</div>' +
        '<div id="mb-rec-msg" class="mb-msg" role="status"></div>' +
      '</form>';
    openDialog("Recover account", html, function (overlay) {
      var form = overlay.querySelector("#mb-recovery-form");
      var user = overlay.querySelector("#mb-rec-user");
      var send = overlay.querySelector("#mb-rec-send");
      var step2 = overlay.querySelector("#mb-rec-step2");
      var code = overlay.querySelector("#mb-rec-code");
      var pw = overlay.querySelector("#mb-rec-pw");
      var pw2 = overlay.querySelector("#mb-rec-pw2");
      var submit = overlay.querySelector("#mb-rec-submit");
      var msg = overlay.querySelector("#mb-rec-msg");

      send.addEventListener("click", function () {
        var username = user.value.trim();
        if (!username) {
          setMessage(msg, "Enter your Matrix username.", "error");
          user.focus();
          return;
        }
        send.disabled = true;
        setMessage(msg, "Sending code...", "");
        api("/api/code/recovery/request", {username: username}).then(function (data) {
          setMessage(msg, data.message || "If that account has a recovery email, a code has been sent to it.", "ok");
          step2.classList.remove("mb-hidden");
          code.focus();
        }).catch(function (error) {
          setMessage(msg, error.message, "error");
        }).then(function () {
          send.disabled = false;
        });
      });

      form.addEventListener("submit", function (event) {
        event.preventDefault();
        var username = user.value.trim();
        var codeValue = code.value.trim();
        var newPassword = pw.value;
        if (!username || !codeValue || !newPassword) {
          setMessage(msg, "Enter the code and your new password.", "error");
          return;
        }
        if (newPassword !== pw2.value) {
          setMessage(msg, "The two passwords do not match.", "error");
          pw2.focus();
          return;
        }
        submit.disabled = true;
        setMessage(msg, "Resetting password...", "");
        api("/api/code/recovery/complete", {
          username: username,
          code: codeValue,
          new_password: newPassword
        }).then(function (data) {
          setMessage(msg, data.message || "Password reset. You can now sign in.", "ok");
          step2.classList.add("mb-hidden");
          send.classList.add("mb-hidden");
          user.disabled = true;
        }).catch(function (error) {
          setMessage(msg, error.message, "error");
        }).then(function () {
          submit.disabled = false;
        });
      });
    });
  }

  function openEmailDialog() {
    var html =
      '<form class="mb-form" id="mb-email-form">' +
        '<p class="mb-note">Add or change the email used for password resets. A code is sent to the new address.</p>' +
        '<label class="mb-label" for="mb-em-user">Matrix username</label>' +
        '<input class="mb-input" id="mb-em-user" type="text" autocomplete="username" placeholder="moonburst or @moonburst:moonburst.net" required>' +
        '<label class="mb-label" for="mb-em-pw">Current password</label>' +
        '<input class="mb-input" id="mb-em-pw" type="password" autocomplete="current-password" placeholder="Current password" required>' +
        '<label class="mb-label" for="mb-em-email">Recovery email</label>' +
        '<input class="mb-input" id="mb-em-email" type="email" autocomplete="email" placeholder="you@example.com" required>' +
        '<div class="mb-actions">' +
          '<button type="button" class="mb-btn mb-btn-secondary" id="mb-em-send">Send code</button>' +
        '</div>' +
        '<div id="mb-em-step2" class="mb-hidden">' +
          '<label class="mb-label" for="mb-em-code">Code from email</label>' +
          '<input class="mb-input" id="mb-em-code" type="text" inputmode="numeric" autocomplete="one-time-code" placeholder="6-digit code">' +
          '<div class="mb-actions">' +
            '<button type="submit" class="mb-btn" id="mb-em-submit">Save recovery email</button>' +
          '</div>' +
        '</div>' +
        '<div id="mb-em-msg" class="mb-msg" role="status"></div>' +
      '</form>';
    openDialog("Recovery email", html, function (overlay) {
      var form = overlay.querySelector("#mb-email-form");
      var user = overlay.querySelector("#mb-em-user");
      var pw = overlay.querySelector("#mb-em-pw");
      var email = overlay.querySelector("#mb-em-email");
      var send = overlay.querySelector("#mb-em-send");
      var step2 = overlay.querySelector("#mb-em-step2");
      var code = overlay.querySelector("#mb-em-code");
      var submit = overlay.querySelector("#mb-em-submit");
      var msg = overlay.querySelector("#mb-em-msg");

      send.addEventListener("click", function () {
        var username = user.value.trim();
        var password = pw.value;
        var address = email.value.trim();
        if (!username || !password || !address) {
          setMessage(msg, "Enter your username, current password, and email address.", "error");
          return;
        }
        send.disabled = true;
        setMessage(msg, "Sending code...", "");
        api("/api/code/email/request", {
          username: username,
          password: password,
          email: address
        }).then(function (data) {
          setMessage(msg, data.message || "Code sent.", "ok");
          step2.classList.remove("mb-hidden");
          pw.disabled = true;
          user.disabled = true;
          email.disabled = true;
          code.focus();
        }).catch(function (error) {
          setMessage(msg, error.message, "error");
        }).then(function () {
          send.disabled = false;
        });
      });

      form.addEventListener("submit", function (event) {
        event.preventDefault();
        var username = user.value.trim();
        var address = email.value.trim();
        var codeValue = code.value.trim();
        if (!codeValue) {
          setMessage(msg, "Enter the code from your email.", "error");
          code.focus();
          return;
        }
        submit.disabled = true;
        setMessage(msg, "Saving recovery email...", "");
        api("/api/code/email/complete", {
          username: username,
          email: address,
          code: codeValue
        }).then(function (data) {
          setMessage(msg, data.message || "Recovery email saved.", "ok");
          step2.classList.add("mb-hidden");
          send.classList.add("mb-hidden");
          code.disabled = true;
        }).catch(function (error) {
          setMessage(msg, error.message, "error");
        }).then(function () {
          submit.disabled = false;
        });
      });
    });
  }

  function shouldHideAuthText(text) {
    if (!text || text.length > 60) return false;
    if (text === "or") return true;
    if (text.indexOf("single sign-on") !== -1 || text.indexOf("single sign on") !== -1) return true;
    if (text.indexOf("could not register") !== -1) return true;
    if (text.indexOf("continue with ") === 0) return true;
    return false;
  }

  function sweepAuth() {
    var authPage = document.querySelector(".auth-page");
    if (!authPage) return;

    var nodes = authPage.querySelectorAll("button, a, p, span, h4");
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (node.closest("#moonburst-recovery")) continue;
      var text = (node.textContent || "").trim().toLowerCase();
      if (shouldHideAuthText(text)) {
        var target = node.closest("button, a, [class*='divider'], [class*='Divider']") || node;
        target.style.display = "none";
      }
    }

    if (document.getElementById("moonburst-recovery")) return;
    var form = authPage.querySelector("form.login-form") ||
      authPage.querySelector(".auth-card-surface");
    if (!form || !form.parentNode) return;
    var box = document.createElement("div");
    box.id = "moonburst-recovery";
    box.className = "mb-auth-recovery";
    var button = document.createElement("button");
    button.type = "button";
    button.className = "mb-link-btn";
    button.textContent = "Recover account with an email code";
    button.addEventListener("click", openRecoveryDialog);
    box.appendChild(button);
    form.parentNode.insertBefore(box, form.nextSibling);
  }

  function sweepSettings() {
    if (window.location.pathname.indexOf("/settings/account") !== 0) return;
    if (document.getElementById("moonburst-email-section")) return;
    var root = document.querySelector(".settings-stack") || document.querySelector("main");
    if (!root) return;
    var section = document.createElement("section");
    section.id = "moonburst-email-section";
    section.className = "mb-settings-card";
    section.innerHTML =
      '<h2>Recovery email</h2>' +
      '<p class="mb-note">Set or change the email used to reset your password.</p>' +
      '<button type="button" class="mb-btn" id="moonburst-email-btn">Add or change recovery email</button>';
    section.querySelector("#moonburst-email-btn").addEventListener("click", openEmailDialog);
    root.appendChild(section);
  }

  function sweep() {
    injectStyle();
    sweepAuth();
    sweepSettings();
  }

  var pendingSweep = false;
  function scheduleSweep() {
    if (pendingSweep) return;
    pendingSweep = true;
    var run = function () {
      pendingSweep = false;
      sweep();
    };
    if (window.requestAnimationFrame) {
      window.requestAnimationFrame(run);
    } else {
      setTimeout(run, 16);
    }
  }

  var observer = new MutationObserver(scheduleSweep);
  observer.observe(document.documentElement, {childList: true, subtree: true});
  scheduleSweep();
})();
