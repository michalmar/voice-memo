import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createCanvas, joinSession } from "@github/copilot-sdk/extension";

const extensionDirectory = dirname(fileURLToPath(import.meta.url));
const repositoryRoot = resolve(extensionDirectory, "../../..");
const servers = new Map();
let activeInstall = null;

function writeJson(res, statusCode, value) {
    res.writeHead(statusCode, {
        "Cache-Control": "no-store",
        "Content-Type": "application/json; charset=utf-8",
    });
    res.end(JSON.stringify(value));
}

function sendEvent(entry, event, data) {
    const payload = `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
    for (const client of entry.eventClients) {
        client.write(payload);
    }
}

function runCommand(command, args, options = {}) {
    return new Promise((resolvePromise) => {
        const child = spawn(command, args, {
            cwd: repositoryRoot,
            env: process.env,
            stdio: ["ignore", "pipe", "pipe"],
            ...options,
        });
        let stdout = "";
        let stderr = "";
        let timedOut = false;
        const timeout = options.timeout
            ? setTimeout(() => {
                  timedOut = true;
                  child.kill("SIGTERM");
              }, options.timeout)
            : null;

        child.stdout.on("data", (chunk) => {
            stdout += chunk.toString();
        });
        child.stderr.on("data", (chunk) => {
            stderr += chunk.toString();
        });
        child.on("error", (error) => {
            if (timeout) clearTimeout(timeout);
            resolvePromise({ code: null, error, stderr, stdout, timedOut });
        });
        child.on("close", (code, signal) => {
            if (timeout) clearTimeout(timeout);
            resolvePromise({ code, error: null, signal, stderr, stdout, timedOut });
        });
    });
}

async function detectWiredIphone() {
    const result = await runCommand(
        "xcrun",
        ["devicectl", "list", "devices", "--json-output", "-"],
        { timeout: 15_000 },
    );

    if (result.error) {
        return {
            connected: false,
            detail: `Unable to check devices: ${result.error.message}`,
            state: "error",
        };
    }
    if (result.timedOut) {
        return {
            connected: false,
            detail: "Device check timed out. Confirm Xcode is installed and responsive.",
            state: "error",
        };
    }
    if (result.code !== 0) {
        return {
            connected: false,
            detail:
                result.stderr.trim() ||
                `Device check exited with status ${result.code ?? "unknown"}.`,
            state: "error",
        };
    }

    try {
        const devices = JSON.parse(result.stdout).result?.devices ?? [];
        const iphones = devices.filter((device) => {
            const hardware = device.hardwareProperties ?? {};
            const connection = device.connectionProperties ?? {};
            const platform = String(hardware.platform ?? "").toLowerCase();
            const model = String(
                hardware.marketingName ?? hardware.deviceType ?? "",
            ).toLowerCase();
            const transport = String(connection.transportType ?? "").toLowerCase();
            return (
                platform === "ios" &&
                model.startsWith("iphone") &&
                (transport === "usb" || transport === "wired")
            );
        });

        if (iphones.length === 0) {
            return {
                connected: false,
                detail: "No iPhone detected over USB.",
                state: "disconnected",
            };
        }

        const device = iphones[0];
        const hardware = device.hardwareProperties ?? {};
        const connection = device.connectionProperties ?? {};
        const properties = device.deviceProperties ?? {};
        const name = String(
            properties.name ?? hardware.marketingName ?? "iPhone",
        );
        const pairing = String(connection.pairingState ?? "unknown");
        return {
            connected: true,
            detail:
                iphones.length === 1
                    ? `${name} connected over USB (${pairing}).`
                    : `${iphones.length} iPhones connected over USB.`,
            name,
            pairing,
            state: "connected",
        };
    } catch (error) {
        return {
            connected: false,
            detail: `Could not read the device list: ${error.message}`,
            state: "error",
        };
    }
}

async function refreshDeviceStatus(entry) {
    entry.device = await detectWiredIphone();
    sendEvent(entry, "device", entry.device);
    return entry.device;
}

function startInstaller(entry, platform) {
    if (activeInstall) {
        return {
            accepted: false,
            message: `${activeInstall.platform} installation is already running.`,
        };
    }

    if (platform === "ios" && !entry.device.connected) {
        return {
            accepted: false,
            message: "Connect an iPhone over USB before installing the iOS app.",
        };
    }

    const scriptName = platform === "ios" ? "install-ios.sh" : "install-macos.sh";
    const scriptPath = join(repositoryRoot, "scripts", scriptName);
    const child = spawn("/bin/bash", [scriptPath], {
        cwd: repositoryRoot,
        env: process.env,
        stdio: ["ignore", "pipe", "pipe"],
    });
    const startedAt = new Date().toISOString();
    activeInstall = { child, platform, startedAt };
    entry.run = {
        exitCode: null,
        output: "",
        platform,
        running: true,
        startedAt,
        succeeded: null,
    };
    sendEvent(entry, "run", entry.run);

    const appendOutput = (stream, chunk) => {
        const text = chunk.toString();
        entry.run.output += text;
        sendEvent(entry, "output", { stream, text });
    };
    child.stdout.on("data", (chunk) => appendOutput("stdout", chunk));
    child.stderr.on("data", (chunk) => appendOutput("stderr", chunk));
    child.on("error", (error) => {
        appendOutput("stderr", `Failed to start installer: ${error.message}\n`);
    });
    child.on("close", (code, signal) => {
        entry.run = {
            ...entry.run,
            completedAt: new Date().toISOString(),
            exitCode: code,
            running: false,
            signal,
            succeeded: code === 0,
        };
        activeInstall = null;
        sendEvent(entry, "run", entry.run);
        void refreshDeviceStatus(entry);
    });

    return { accepted: true, platform, startedAt };
}

function renderHtml() {
    return `<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>VoicePrompt installer</title>
    <style>
      :root { color-scheme: light dark; }
      * { box-sizing: border-box; }
      body {
        margin: 0;
        background: var(--background-color-default, #fff);
        color: var(--text-color-default, #1f2328);
        font-family: var(--font-sans, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif);
        font-size: var(--text-body-medium, 14px);
        line-height: var(--leading-body-medium, 20px);
      }
      main { display: grid; gap: 16px; margin: 0 auto; max-width: 760px; padding: 24px; }
      h1 { font-size: var(--text-title-large, 26px); line-height: var(--leading-title-large, 32px); margin: 0; }
      p { margin: 0; }
      .muted { color: var(--text-color-muted, #656d76); }
      .card {
        border: 1px solid var(--border-color-default, #d0d7de);
        border-radius: 12px;
        display: grid;
        gap: 14px;
        padding: 18px;
      }
      .row { align-items: center; display: flex; flex-wrap: wrap; gap: 10px; justify-content: space-between; }
      .status { align-items: center; display: flex; gap: 9px; font-weight: var(--font-weight-semibold, 600); }
      .dot { background: var(--text-color-muted, #656d76); border-radius: 50%; height: 10px; width: 10px; }
      .dot.connected { background: #1a7f37; }
      .dot.error { background: var(--true-color-red, #cf222e); }
      button {
        background: var(--text-color-default, #1f2328);
        border: 1px solid transparent;
        border-radius: 8px;
        color: var(--background-color-default, #fff);
        cursor: pointer;
        font: inherit;
        font-weight: var(--font-weight-semibold, 600);
        min-height: 36px;
        padding: 7px 14px;
      }
      button.secondary {
        background: transparent;
        border-color: var(--border-color-default, #d0d7de);
        color: var(--text-color-default, #1f2328);
      }
      button:disabled { cursor: not-allowed; opacity: .5; }
      button:focus-visible { outline: 2px solid var(--color-focus-outline, #0969da); outline-offset: 2px; }
      #ios-actions[hidden] { display: none; }
      #result { font-weight: var(--font-weight-semibold, 600); min-height: 20px; }
      #result.success { color: #1a7f37; }
      #result.failure { color: var(--true-color-red, #cf222e); }
      pre {
        background: color-mix(in srgb, var(--background-color-default, #fff) 93%, var(--text-color-default, #1f2328));
        border: 1px solid var(--border-color-default, #d0d7de);
        border-radius: 8px;
        font-family: var(--font-mono, "SFMono-Regular", Consolas, monospace);
        font-size: var(--text-code-inline, 12px);
        margin: 0;
        max-height: 320px;
        min-height: 100px;
        overflow: auto;
        padding: 12px;
        white-space: pre-wrap;
      }
      body {
        background:
          radial-gradient(900px 360px at 10% -10%, color-mix(in srgb, #0a84ff 18%, transparent), transparent 70%),
          radial-gradient(700px 320px at 100% 0%, color-mix(in srgb, #bf5af2 16%, transparent), transparent 70%),
          var(--background-color-default, #fff);
      }
      h1 { font-size: 28px; letter-spacing: -0.02em; }
      .card.device { align-items: center; grid-template-columns: auto 1fr auto; gap: 18px; padding: 20px; box-shadow: 0 6px 24px rgba(0,0,0,.08); transition: border-color .2s, box-shadow .2s; }
      .card.device.on { border-color: #30d158; box-shadow: 0 6px 28px color-mix(in srgb, #30d158 28%, transparent); }
      .grow { display: grid; gap: 2px; min-width: 0; }
      .card-title { font-size: 18px; font-weight: 700; letter-spacing: -0.01em; }
      .actions { align-items: flex-end; display: flex; flex-direction: column; gap: 8px; }
      .icon-tile {
        align-items: center; border-radius: 18px; color: #fff; display: flex; height: 72px; justify-content: center; width: 72px;
        box-shadow: inset 0 1px 0 rgba(255,255,255,.35), 0 8px 18px rgba(0,0,0,.18);
      }
      .icon-tile.phone { background: linear-gradient(145deg, #0a84ff, #5e5ce6); }
      .icon-tile.mac { background: linear-gradient(145deg, #bf5af2, #ff375f); }
      .card.device.on .icon-tile.phone { animation: pulse 2.4s ease-in-out infinite; }
      #iphone-card:not(.on) .icon-tile.phone { filter: grayscale(.85); opacity: .7; }
      .dot.connected { box-shadow: 0 0 0 4px color-mix(in srgb, #30d158 25%, transparent); background: #30d158; }
      button { background: linear-gradient(180deg, #2f93ff, #0a6fe0); box-shadow: 0 2px 8px rgba(10,111,224,.35); color: #fff; }
      button.secondary { background: transparent; box-shadow: none; color: var(--text-color-default, #1f2328); }
      @keyframes pulse { 0%,100% { transform: scale(1); } 50% { transform: scale(1.06); } }
      @media (max-width: 560px) { .card.device { grid-template-columns: auto 1fr; } .actions { align-items: stretch; flex-direction: row; grid-column: 1 / -1; } }
    </style>
  </head>
  <body>
    <main>
      <header>
        <h1>VoicePrompt installer</h1>
        <p class="muted">Install the current repository build on this Mac or a connected iPhone.</p>
      </header>
      <section class="card device" id="iphone-card">
        <div class="icon-tile phone" aria-hidden="true">
          <svg viewBox="0 0 64 64" width="44" height="44" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round">
            <rect x="19" y="6" width="26" height="52" rx="6"/>
            <path d="M28 12h8" />
            <circle cx="32" cy="51" r="1.6" fill="currentColor" stroke="none"/>
            <path d="M25 25c4-4 10-4 14 0M28 30c2.5-2.2 5.5-2.2 8 0" />
            <circle cx="32" cy="35" r="1.6" fill="currentColor" stroke="none"/>
          </svg>
        </div>
        <div class="grow">
          <div class="card-title">iPhone</div>
          <div class="status"><span id="device-dot" class="dot"></span><span id="device-title">Checking for iPhone…</span></div>
          <p id="device-detail" class="muted">Reading Xcode device status.</p>
        </div>
        <div class="actions">
          <button id="refresh" class="secondary" type="button">↻ Refresh</button>
          <span id="ios-actions" hidden><button id="install-ios" type="button">Install iOS app</button></span>
        </div>
      </section>
      <section class="card device">
        <div class="icon-tile mac" aria-hidden="true">
          <svg viewBox="0 0 64 64" width="44" height="44" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round">
            <rect x="8" y="10" width="48" height="32" rx="4"/>
            <path d="M24 52h16M32 42v10" />
            <circle cx="32" cy="26" r="5"/>
          </svg>
        </div>
        <div class="grow">
          <div class="card-title">Mac</div>
          <div class="status"><span class="dot connected"></span>This computer</div>
          <p class="muted">Build, install, and launch VoicePromptMac.</p>
        </div>
        <div class="actions">
          <button id="install-macos" type="button">Install macOS app</button>
        </div>
      </section>
      <section class="card">
        <div id="result" aria-live="polite">Ready.</div>
        <pre id="output" aria-label="Installer output">Installer output will appear here.</pre>
      </section>
    </main>
    <script>
      const elements = {
        detail: document.querySelector("#device-detail"),
        dot: document.querySelector("#device-dot"),
        installIos: document.querySelector("#install-ios"),
        installMacos: document.querySelector("#install-macos"),
        iosActions: document.querySelector("#ios-actions"),
        output: document.querySelector("#output"),
        refresh: document.querySelector("#refresh"),
        result: document.querySelector("#result"),
        title: document.querySelector("#device-title"),
      };

      function setBusy(busy) {
        elements.installIos.disabled = busy;
        elements.installMacos.disabled = busy;
        elements.refresh.disabled = busy;
      }

      function showDevice(device) {
        elements.dot.className = "dot " + device.state;
        elements.title.textContent = device.connected ? "iPhone connected" : "iPhone not connected";
        elements.detail.textContent = device.detail;
        elements.iosActions.hidden = !device.connected;
        document.querySelector("#iphone-card").classList.toggle("on", device.connected);
      }

      function showRun(run) {
        if (!run) return;
        setBusy(run.running);
        elements.result.className = "";
        if (run.running) {
          elements.result.textContent = "Installing " + run.platform.toUpperCase() + " app…";
        } else if (run.succeeded) {
          elements.result.className = "success";
          elements.result.textContent = run.platform.toUpperCase() + " installation completed successfully.";
        } else {
          elements.result.className = "failure";
          elements.result.textContent = run.platform.toUpperCase() + " installation failed (exit " + (run.exitCode ?? run.signal ?? "unknown") + ").";
        }
      }

      async function loadState() {
        const response = await fetch("/api/state", { cache: "no-store" });
        const state = await response.json();
        showDevice(state.device);
        showRun(state.run);
        if (state.run?.output) elements.output.textContent = state.run.output;
      }

      async function post(path) {
        const response = await fetch(path, { method: "POST" });
        const result = await response.json();
        if (!response.ok) {
          elements.result.className = "failure";
          elements.result.textContent = result.message || "Request failed.";
        }
        return result;
      }

      elements.refresh.addEventListener("click", async () => {
        elements.refresh.disabled = true;
        await post("/api/refresh");
        elements.refresh.disabled = false;
      });
      elements.installIos.addEventListener("click", async () => {
        elements.output.textContent = "";
        await post("/api/install/ios");
      });
      elements.installMacos.addEventListener("click", async () => {
        elements.output.textContent = "";
        await post("/api/install/macos");
      });

      const events = new EventSource("/events");
      events.addEventListener("device", (event) => showDevice(JSON.parse(event.data)));
      events.addEventListener("run", (event) => showRun(JSON.parse(event.data)));
      events.addEventListener("output", (event) => {
        const update = JSON.parse(event.data);
        if (elements.output.textContent === "Installer output will appear here.") elements.output.textContent = "";
        elements.output.textContent += update.text;
        elements.output.scrollTop = elements.output.scrollHeight;
      });
      events.onerror = () => {
        if (!elements.result.className) elements.result.textContent = "Reconnecting to installer service…";
      };

      loadState().catch((error) => {
        elements.result.className = "failure";
        elements.result.textContent = "Could not load installer state: " + error.message;
      });
    </script>
  </body>
</html>`;
}

async function startServer(instanceId) {
    const entry = {
        device: {
            connected: false,
            detail: "Checking Xcode device status.",
            state: "disconnected",
        },
        eventClients: new Set(),
        run: null,
        server: null,
        url: null,
    };

    const server = createServer(async (req, res) => {
        const url = new URL(req.url ?? "/", "http://127.0.0.1");
        if (req.method === "GET" && url.pathname === "/") {
            res.writeHead(200, {
                "Cache-Control": "no-store",
                "Content-Security-Policy":
                    "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'",
                "Content-Type": "text/html; charset=utf-8",
            });
            res.end(renderHtml());
            return;
        }
        if (req.method === "GET" && url.pathname === "/api/state") {
            writeJson(res, 200, { device: entry.device, run: entry.run });
            return;
        }
        if (req.method === "GET" && url.pathname === "/events") {
            res.writeHead(200, {
                "Cache-Control": "no-cache",
                Connection: "keep-alive",
                "Content-Type": "text/event-stream",
            });
            res.write(": connected\n\n");
            entry.eventClients.add(res);
            req.on("close", () => entry.eventClients.delete(res));
            return;
        }
        if (req.method === "POST" && url.pathname === "/api/refresh") {
            writeJson(res, 200, await refreshDeviceStatus(entry));
            return;
        }
        if (req.method === "POST" && url.pathname.startsWith("/api/install/")) {
            const platform = url.pathname.slice("/api/install/".length);
            if (platform !== "ios" && platform !== "macos") {
                writeJson(res, 404, { message: "Unknown installation target." });
                return;
            }
            const result = startInstaller(entry, platform);
            writeJson(res, result.accepted ? 202 : 409, result);
            return;
        }
        writeJson(res, 404, { message: "Not found." });
    });

    entry.server = server;
    await new Promise((resolvePromise, reject) => {
        server.once("error", reject);
        server.listen(0, "127.0.0.1", resolvePromise);
    });
    const address = server.address();
    const port = typeof address === "object" && address ? address.port : 0;
    entry.url = `http://127.0.0.1:${port}/`;
    servers.set(instanceId, entry);
    await refreshDeviceStatus(entry);
    return entry;
}

await joinSession({
    canvases: [
        createCanvas({
            id: "voiceprompt-installer",
            displayName: "VoicePrompt installer",
            description:
                "Checks for a wired iPhone and runs the VoicePrompt iOS or macOS installer with live error output.",
            inputSchema: {
                type: "object",
                additionalProperties: false,
            },
            actions: [
                {
                    name: "refresh_device_status",
                    description: "Check whether an iPhone is connected to this Mac over USB.",
                    handler: async (ctx) => {
                        const entry = servers.get(ctx.instanceId);
                        return entry
                            ? await refreshDeviceStatus(entry)
                            : await detectWiredIphone();
                    },
                },
            ],
            open: async (ctx) => {
                let entry = servers.get(ctx.instanceId);
                if (!entry) {
                    entry = await startServer(ctx.instanceId);
                } else {
                    await refreshDeviceStatus(entry);
                }
                return {
                    status: entry.device.detail,
                    title: "VoicePrompt installer",
                    url: entry.url,
                };
            },
            onClose: async (ctx) => {
                const entry = servers.get(ctx.instanceId);
                if (!entry) return;
                servers.delete(ctx.instanceId);
                for (const client of entry.eventClients) {
                    client.end();
                }
                await new Promise((resolvePromise) =>
                    entry.server.close(() => resolvePromise()),
                );
            },
        }),
    ],
});
