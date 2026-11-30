// OX Launcher. Copyright (c) 2026 OX. Apache-2.0.
// Loaded before app.js so even a syntax error in app.js is reported on screen.
"use strict";
window.addEventListener("error", (e) => { const t = document.getElementById("toast"); if (t) { t.textContent = "Launcher error: " + e.message + " (line " + e.lineno + ")"; t.className = "toast err"; t.hidden = false; } });
window.addEventListener("unhandledrejection", (e) => { const t = document.getElementById("toast"); if (t) { t.textContent = "Launcher error: " + ((e.reason && e.reason.message) || e.reason); t.className = "toast err"; t.hidden = false; } });
