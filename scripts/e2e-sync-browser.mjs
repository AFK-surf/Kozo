// Web actions for the native single-file E2E. All writes go through the app's
// accessible controls, keyboard and file chooser in a real Chromium profile.
import { createRequire } from "node:module";
import { createInterface } from "node:readline";
import { execFileSync } from "node:child_process";

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.KOZO_PLAYWRIGHT_MODULE || "playwright-core");
const profile = process.argv[2];
const desktop = process.env.KOZO_E2E_DESKTOP === "1";
let context;
let page;
let tabs = [];
let errors = [];
let warnings = [];
let requests = [];
let localMedia = [];
let quotaSession;
let pickerTrace = [];
let downloadTrace = [];

function watch(tab) {
  tab.on("pageerror", (error) => errors.push(error.message));
  tab.on("console", (message) => {
    if (message.type() === "warning" || message.type() === "error") warnings.push(message.text());
  });
  tab.on("response", (response) => {
    const path = new URL(response.url()).pathname;
    if (path.startsWith("/api/")) requests.push([path, response.status()]);
    if (path.startsWith("/_kozo_local_media/")) localMedia.push({ tab, response });
  });
}

async function click(name, role, root = page) {
  const element = role ? root.getByRole(role, { name, exact: true }) : root.getByLabel(name, { exact: true });
  // The Invar semantic elements are an accessible keyboard surface for a
  // canvas. Enter invokes the actual control rather than intercepting its API.
  await element.focus();
  await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(resolve)));
  await page.keyboard.press("Enter");
}

async function press(element) {
  await element.waitFor();
  const handle = await element.elementHandle();
  await handle.waitForElementState("stable");
  const box = await handle.boundingBox();
  await handle.dispose();
  if (!box) throw new Error("the control did not lay out");
  const x = box.x + box.width / 2;
  const y = box.y + box.height / 2;
  if (desktop) await page.mouse.click(x, y);
  else await page.touchscreen.tap(x, y);
  return box;
}

function recoveryItem(fileName) {
  return page.getByRole("dialog", { name: "Needs attention", exact: true })
    .getByRole("group", { name: fileName, exact: true });
}

function nodeMatch(text) {
  return page.waitForFunction((wanted) => {
    if (document.activeElement?.id === "ime" && document.activeElement.value === wanted) return true;
    const tree = document.querySelector('[aria-label="Invar Application"]');
    return tree && Array.from(tree.querySelectorAll("[aria-label], [role]")).some(
      (node) => node.getAttribute("aria-label") === wanted
        || node.getAttribute("aria-description") === wanted
        || node.getAttribute("aria-valuetext") === wanted
        || node.textContent === wanted,
    );
  }, text);
}

async function focusFirstLine() {
  if (!await page.evaluate(() => document.activeElement?.id === "ime")) {
    await page.getByRole("textbox", { name: "Document", exact: true }).waitFor();
    // The semantic textbox becomes the real host textarea when focused.
    if (desktop) await page.mouse.click(370, 132);
    else await page.touchscreen.tap(60, 88);
    await page.waitForFunction(() => document.activeElement?.id === "ime");
  }
  await page.keyboard.press("Control+Home");
}

async function openDocuments() {
  if (!await page.getByRole("button", { name: /^Switch workspace:/ }).isVisible()) {
    await click("Documents", "button");
  }
}

async function openWorkspacePicker(name) {
  await openDocuments();
  const label = name === undefined ? /^Switch workspace:/ : `Switch workspace: ${name}`;
  const available = page.getByLabel("Offline availability", { exact: true });
  if (await available.isVisible()) return;
  await click(label, "button");
  await available.waitFor();
}

async function openOfflineAvailability(name) {
  await openWorkspacePicker(name);
  await click("Offline availability");
}

function chromeFixturePid() {
  const lines = execFileSync("ps", ["-Ao", "pid=,ppid=,uid=,args="], { encoding: "utf8" }).trim().split("\n");
  const marker = `--user-data-dir=${profile}`;
  const matches = lines.map((line) => line.trim().split(/\s+/)).filter(
    ([pid, parent, user, ...args]) => Number(pid) > 0 && Number(parent) === process.pid
      && Number(user) === process.getuid() && args.includes(marker),
  );
  if (matches.length !== 1) throw new Error(`expected one owned Chrome process for the fixture profile, found ${matches.length}`);
  return Number(matches[0][0]);
}

async function assertExited(pid) {
  const deadline = performance.now() + 2000;
  while (performance.now() < deadline) {
    try {
      const state = execFileSync("ps", ["-p", String(pid), "-o", "stat="], { encoding: "utf8" }).trim();
      if (state.startsWith("Z")) return; // exited, awaiting reaping by Playwright
    } catch (error) {
      if (error.status === 1) return;
      throw error;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Chrome fixture PID ${pid} is still live after SIGKILL`);
}

async function tracePicker() {
  const cdp = await context.newCDPSession(page);
  await cdp.send("Runtime.evaluate", { expression: `(() => {
    const host = window.__mbhost.appCalls;
    const tell = host.tell;
    const click = HTMLInputElement.prototype.click;
    const trace = [];
    const note = (event) => trace.push([event, navigator.userActivation.isActive]);
    host.tell = function (name, ...args) {
      if (name === "kozo.pick") note(name);
      return tell.call(this, name, ...args);
    };
    HTMLInputElement.prototype.click = function (...args) {
      if (this.type === "file") note("input.click");
      return click.apply(this, args);
    };
    window.kozoFinishPickerTrace = () => {
      host.tell = tell;
      HTMLInputElement.prototype.click = click;
      delete window.kozoFinishPickerTrace;
      return trace;
    };
  })()`, userGesture: false });
  return async () => {
    const reply = await cdp.send("Runtime.evaluate", {
      expression: "window.kozoFinishPickerTrace()", returnByValue: true, userGesture: false,
    });
    pickerTrace = reply.result.value;
    await cdp.detach();
  };
}

async function traceDownload() {
  const describePage = async () => ({
    url: page.url(),
    focus: await page.evaluate(() => document.activeElement?.getAttribute("aria-label")),
    tree: await page.locator('[aria-label="Invar Application"]').ariaSnapshot({ timeout: 1000 }).catch(() => ""),
  });
  const before = await describePage();
  const cdp = await context.newCDPSession(page);
  await cdp.send("Runtime.evaluate", { expression: `(() => {
    const host = window.__mbhost.appCalls;
    const tell = host.tell;
    const said = host.said;
    const click = HTMLAnchorElement.prototype.click;
    const pending = new Map();
    const trace = [];
    host.tell = function (name, ...args) {
      if (name === "kozo.store") {
        const value = JSON.parse(args[0]);
        if (value.op === "text_save" || value.op?.startsWith("zip_") || value.op === "get_at") {
          pending.set(value.id, value.op);
          trace.push({ op: value.op, owner: !!value.owner, ws: !!value.ws, generation: !!value.generation });
        }
      }
      return tell.call(this, name, ...args);
    };
    host.said = function (name, ...args) {
      const reply = said.call(this, name, ...args);
      if (name === "kozo.answers" && reply) {
        for (const answer of JSON.parse(reply)) {
          const op = pending.get(answer.store);
          if (op) {
            trace.push({ op, ok: answer.ok, error: answer.error });
            pending.delete(answer.store);
          }
        }
      }
      return reply;
    };
    HTMLAnchorElement.prototype.click = function (...args) {
      if (this.download) trace.push({ download: true, active: navigator.userActivation.isActive });
      return click.apply(this, args);
    };
    window.kozoFinishDownloadTrace = () => {
      host.tell = tell;
      host.said = said;
      HTMLAnchorElement.prototype.click = click;
      delete window.kozoFinishDownloadTrace;
      return trace;
    };
  })()`, userGesture: false });
  return async () => {
    const reply = await cdp.send("Runtime.evaluate", {
      expression: "window.kozoFinishDownloadTrace()", returnByValue: true, userGesture: false,
    });
    downloadTrace = reply.result.value;
    await cdp.detach();
    console.error("E2E ZIP browser trace", JSON.stringify({ before, after: await describePage(), operations: downloadTrace }));
  };
}

async function authCookieNames() {
  const host = new URL(page.url()).hostname;
  return (await context.cookies()).filter((cookie) => cookie.domain === host
    && (cookie.name === "kozo_access" || cookie.name === "kozo_refresh")).map((cookie) => cookie.name);
}

const actions = {
  async launch({ origin, offline = false }) {
    context = await chromium.launchPersistentContext(profile, {
      executablePath: process.env.KOZO_CHROME || undefined,
      channel: process.env.KOZO_CHROME ? undefined : "chrome",
      // Chromium suppresses the real file chooser in windows narrower than 400 px.
      viewport: desktop ? { width: 1280, height: 800 } : { width: 430, height: 844 },
      isMobile: !desktop,
      hasTouch: !desktop,
      args: ["--use-angle=swiftshader", "--enable-unsafe-swiftshader"],
    });
    context.setDefaultTimeout(15000);
    errors = [];
    warnings = [];
    requests = [];
    localMedia = [];
    pickerTrace = [];
    downloadTrace = [];
    await context.setOffline(offline);
    page = context.pages()[0] || await context.newPage();
    tabs = [page];
    watch(page);
    await page.goto(origin, { waitUntil: "domcontentloaded" });
  },
  async signIn({ password }) {
    await page.getByLabel("Password", { exact: true }).focus();
    await page.waitForFunction(() => document.activeElement?.id === "ime-pw");
    await page.keyboard.insertText(password);
    await page.getByRole("button", { name: "Sign in", exact: true, disabled: false }).waitFor();
    await click("Sign in", "button");
    await page.getByRole("button", { name: "Documents", exact: true }).waitFor();
  },
  async signInGitHub() {
    const [me] = await Promise.all([
      page.waitForResponse((response) => new URL(response.url()).pathname === "/api/v1/auth/me"
        && response.status() === 200),
      click("Continue with GitHub", "button"),
    ]);
    await actions.waitAuthenticated();
    return { user: (await me.json()).user.id };
  },
  async waitAuthenticated() {
    const me = (response) => new URL(response.url()).pathname === "/api/v1/auth/me" && response.status() === 200;
    if (!requests.some(([path, status]) => path === "/api/v1/auth/me" && status === 200)) {
      await page.waitForResponse(me);
    }
    const names = await authCookieNames();
    if (!names.includes("kozo_access") || !names.includes("kozo_refresh")) {
      throw new Error(`reopened profile authentication cookies: ${names.join(", ") || "none"}`);
    }
  },
  async forgetSessionCookies() {
    await context.clearCookies({ name: /^kozo_(access|refresh)$/ });
    await actions.assertSignedOutCookies();
  },
  async assertSignedOutCookies() {
    if ((await authCookieNames()).length) throw new Error("the fixture profile still has session cookies");
  },
  async open({ url, keepCurrent = false }) {
    if (!keepCurrent || page.url() !== url) await page.goto(url, { waitUntil: "domcontentloaded" });
    await page.getByRole("button", { name: "Documents", exact: true }).waitFor();
  },
  async openTab({ url, offline = false }) {
    page = await context.newPage();
    tabs.push(page);
    watch(page);
    await page.bringToFront();
    await page.goto(url, { waitUntil: "domcontentloaded" });
    if (offline) {
      await page.getByRole("button", { name: "Documents", exact: true }).waitFor();
    }
  },
  async useTab({ index }) {
    page = tabs[index];
    await page.bringToFront();
  },
  async waitText({ text }) {
    await nodeMatch(text);
  },
  async waitLine({ text }) {
    await focusFirstLine();
    await nodeMatch(text);
  },
  async waitPhoto({ digest }) {
    const predicate = (response) => new URL(response.url()).pathname.startsWith("/_kozo_local_media/")
      && response.request().method() === "GET"
      && response.ok() && response.headers()["content-type"]?.startsWith("image/png");
    const observed = [];
    const requestedFull = new Set();
    const deadline = performance.now() + 15000;
    let next = 0;
    while (performance.now() < deadline) {
      const candidate = localMedia[next];
      if (!candidate) {
        const timeout = Math.max(1, deadline - performance.now());
        if (!await page.waitForEvent("response", { predicate, timeout }).catch(() => false)) break;
        continue;
      }
      next++;
      const { tab, response } = candidate;
      if (tab !== page || !predicate(response) || requestedFull.has(response.url())) continue;
      requestedFull.add(response.url());
      const timeout = Math.max(1, Math.ceil(deadline - performance.now()));
      // The renderer may request a preview or only a range. Read the exact
      // local URL again from its owning page and verify the complete bytes.
      const original = await page.evaluate(async ({ url, timeout }) => {
        const full = await fetch(url, { cache: "no-store", signal: AbortSignal.timeout(timeout) });
        if (full.status !== 200 || !full.headers.get("content-type")?.startsWith("image/png")) return null;
        const bytes = await full.arrayBuffer();
        if (!full.headers.has("content-length") || Number(full.headers.get("content-length")) !== bytes.byteLength) return null;
        const hash = await crypto.subtle.digest("SHA-256", bytes);
        const sha256 = Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, "0")).join("");
        return { size: bytes.byteLength, sha256 };
      }, { url: response.url(), timeout }).catch(() => null);
      if (original?.sha256 === digest) return;
      observed.push([response.status(), original?.size ?? null, original?.sha256.slice(0, 12) ?? null]);
    }
    throw new Error("browser did not read the original PNG from local media; complete candidates " + JSON.stringify(observed));
  },
  async playVideo({ digest }) {
    // The visible poster is inside the editable document surface. Use its
    // screen position for a real pointer gesture even when IME owns focus.
    const poster = page.getByLabel("Play video", { exact: true });
    const hit = await press(poster);
    try {
      await page.waitForFunction(() => Array.from(document.querySelectorAll("video")).some(
        (video) => video.currentTime > 0 && !video.error && new URL(video.currentSrc).pathname.startsWith("/_kozo_local_media/"),
      ));
    } catch (error) {
      const player = await page.evaluate(() => ({
        poster: Boolean(document.querySelector('[aria-label="Play video"]')),
        notice: [...document.querySelectorAll('[role="status"]')].map((node) => node.textContent),
        videos: [...document.querySelectorAll("video")].map((video) => ({
          sourceKind: video.currentSrc ? new URL(video.currentSrc).pathname.split("/")[1] : "",
          time: video.currentTime, ready: video.readyState, network: video.networkState,
          paused: video.paused, error: video.error?.code,
        })),
      }));
      const responses = localMedia.filter(({ tab, response }) => tab === page
        && response.headers()["content-type"]?.startsWith("video/"))
        .map(({ response }) => [response.status(), response.headers()["content-range"] ?? "full"]);
      throw new Error(`${error}; touch ${JSON.stringify(hit)}; ` +
        `poster and player ${JSON.stringify(player)}; local video responses ${JSON.stringify(responses)}`);
    }
    const actualDigest = await page.evaluate(async () => {
      const video = [...document.querySelectorAll("video")].find((element) => element.currentTime > 0 && !element.error);
      const response = await fetch(video.currentSrc);
      if (!response.ok) throw new Error(`device video read returned HTTP ${response.status}`);
      return Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", await response.arrayBuffer())),
        (byte) => byte.toString(16).padStart(2, "0")).join("");
    });
    if (actualDigest !== digest) throw new Error("the offline video did not retain its original SHA-256");
  },
  async offline({ enabled }) {
    await context.setOffline(enabled);
    await page.waitForFunction((offline) => navigator.onLine === !offline, enabled);
  },
  async diagnostics() {
    return {
      online: await page.evaluate(() => navigator.onLine),
      tree: await page.locator('[aria-label="Invar Application"]').ariaSnapshot({ timeout: 1000 }).catch(() => ""),
      errors: errors.slice(-12),
      warnings: warnings.slice(-12),
      requests: requests.slice(-24),
    };
  },
  async limitStorage({ bytes }) {
    quotaSession ||= await context.newCDPSession(page);
    const origin = new URL(page.url()).origin;
    await quotaSession.send("Storage.overrideQuotaForOrigin", { origin, quotaSize: bytes });
    const error = await page.evaluate(async () => {
      const name = "kozo-e2e-quota-probe";
      const db = await new Promise((resolve, reject) => {
        const request = indexedDB.open(name, 1);
        request.onupgradeneeded = () => request.result.createObjectStore("probe");
        request.onsuccess = () => resolve(request.result);
        request.onerror = () => reject(request.error);
      }).catch((error) => error);
      if (db instanceof DOMException) return db.name;
      try {
        return await new Promise((resolve) => {
          const transaction = db.transaction("probe", "readwrite");
          transaction.onabort = () => resolve(transaction.error?.name || "AbortError");
          transaction.oncomplete = () => resolve("");
          transaction.objectStore("probe").put(new Uint8Array(65536), 0);
        });
      } finally {
        db.close();
        indexedDB.deleteDatabase(name);
      }
    });
    if (error === "QuotaExceededError") return { quota: "chromium quota" };
    if (error) throw new Error(`unexpected quota probe failure: ${error}`);

    // A quota override on Chrome may leave IndexedDB writes enabled. Fail
    // the actual document transaction at the browser storage API in this case.
    await page.evaluate(() => {
      const put = IDBObjectStore.prototype.put;
      IDBObjectStore.prototype.put = function (...args) {
        if (this.name === "docs") {
          this.transaction.abort();
          throw new DOMException("E2E document write quota", "QuotaExceededError");
        }
        return put.apply(this, args);
      };
    });
    return { quota: "injected IndexedDB quota" };
  },
  async replaceLine({ oldText, newText }) {
    await focusFirstLine();
    await nodeMatch(oldText);
    await page.keyboard.press("Home");
    await page.keyboard.press("Shift+End");
    await page.keyboard.insertText(newText);
    await nodeMatch(newText);
  },
  async legacyDraft({ workspace, path, text }) {
    const draft = await page.evaluate(async ({ workspace, path, text }) => {
      const keySuffix = "/" + encodeURIComponent(workspace) + "/" + encodeURIComponent(path);
      const db = await new Promise((resolve, reject) => {
        const request = indexedDB.open("kozo_offline_v1");
        request.onsuccess = () => resolve(request.result);
        request.onerror = () => reject(request.error);
      });
      try {
        const deadline = performance.now() + 15000;
        while (performance.now() < deadline) {
          const rows = await new Promise((resolve, reject) => {
            const request = db.transaction("docs").objectStore("docs").getAll();
            request.onsuccess = () => resolve(request.result);
            request.onerror = () => reject(request.error);
          });
          const row = rows.find((row) => row.dirty && row.key.endsWith(keySuffix));
          const body = row ? JSON.parse(row.body) : null;
          if (body?.local_body.includes(text)) return body;
          await new Promise((resolve) => setTimeout(resolve, 100));
        }
        throw new Error("the released browser did not persist the edited legacy draft");
      } finally {
        db.close();
      }
    }, { workspace, path, text });
    return { draft };
  },
  async pick({ file }) {
    await page.keyboard.press("Control+k");
    await page.getByRole("dialog").waitFor();
    await page.waitForFunction(() => {
      const input = document.activeElement;
      return input?.id === "ime" && input.getAttribute("aria-label") !== "Document"
        && document.querySelector('[aria-label="Invar Application"] [role="dialog"]') !== null;
    });
    const command = page.getByRole("button", { name: /Insert image or video/ });
    await page.keyboard.insertText("Insert image");
    const endTrace = process.env.KOZO_E2E_TRACE_PICKER === "1" ? await tracePicker() : undefined;
    try {
      const [chooser] = await Promise.all([
        page.waitForEvent("filechooser"),
        press(command),
      ]);
      await chooser.setFiles(file);
    } finally {
      await endTrace?.();
    }
  },
  async control({ name, role }) {
    await click(name, role);
  },
  async openSearchResult({ query, title, path }) {
    await openDocuments();
    await page.getByLabel("Search documents", { exact: true }).focus();
    await page.waitForFunction(() => document.activeElement?.id === "ime"
      && document.activeElement.getAttribute("aria-label") !== "Document");
    await page.keyboard.press("Control+a");
    await page.keyboard.insertText(query);
    await page.waitForFunction((text) => document.activeElement?.id === "ime"
      && document.activeElement.value === text, query);
    console.error("E2E armed the workspace search with the exact fixture query");
    await page.getByRole("button", { name: title, exact: true }).waitFor({ timeout: 35000 });
    console.error("E2E found the requested document in the search results");
    await click(title, "button");
    await page.waitForURL((url) => decodeURI(url.pathname) === path);
    console.error("E2E opened the search result via its document route");
  },
  async createFolder({ name }) {
    await openDocuments();
    await click("New folder", "button");
    const dialog = page.getByRole("dialog", { name: "New folder", exact: true });
    await press(dialog.getByLabel("Folder name", { exact: true }));
    await page.waitForFunction(() => document.activeElement?.id === "ime"
      && document.activeElement.getAttribute("aria-label") === "Folder name");
    await page.keyboard.insertText(name);
    await click("Create", "button", dialog);
    await dialog.waitFor({ state: "hidden" });
  },
  async moveCurrent({ folder, path }) {
    await actions.openDocumentActions();
    await click("Move to folder…", "button");
    const dialog = page.getByRole("dialog", { name: "Move document", exact: true });
    const filter = dialog.getByLabel("Filter folders…", { exact: true });
    if (!await page.evaluate(() => document.activeElement?.id === "ime"
      && document.activeElement.getAttribute("aria-label") === "Filter folders…")) {
      await press(filter);
    }
    await page.waitForFunction(() => document.activeElement?.id === "ime"
      && document.activeElement.getAttribute("aria-label") === "Filter folders…");
    await page.keyboard.insertText(folder);
    await click(`Folder ${folder}`, "button", dialog);
    const destination = path.split("/").slice(3).join("/");
    await dialog.getByText(destination, { exact: false }).waitFor();
    await press(dialog.getByRole("button", { name: "Move", exact: true }));
    await dialog.waitFor({ state: "hidden" });
    await page.waitForURL((url) => decodeURI(url.pathname) === path);
  },
  async trashCurrent() {
    await actions.openDocumentActions();
    await click("Move to trash", "button");
  },
  async restoreFromTrash({ fileName }) {
    await openDocuments();
    await click("Trash", "button");
    await page.getByText(fileName, { exact: true }).waitFor();
    // The isolated corpus has exactly one Trash item, created just above.
    await click("Restore", "button");
    await page.getByText("Trash is empty.", { exact: true }).waitFor();
    await click("Back to documents", "button");
  },
  async createDocument({ text }) {
    await openDocuments();
    const old = page.url();
    await click("New document", "button");
    await page.waitForURL((url) => url.href !== old && url.pathname.endsWith(".md"));
    await focusFirstLine();
    await page.keyboard.insertText(text);
    await nodeMatch(text);
  },
  async restoreBackup({ name, file }) {
    const review = page.getByRole("dialog", { name: "Needs attention", exact: true });
    if (await review.isVisible()) {
      await page.keyboard.press("Escape");
      await review.waitFor({ state: "hidden" });
    }
    await openWorkspacePicker(name);
    await click("Restore offline backup…", "button");
    const dialog = page.getByRole("dialog", { name: "Restore offline backup", exact: true });
    const prior = new URL(page.url()).pathname;
    const finishTrace = process.env.KOZO_E2E_TRACE_DOWNLOAD === "1" ? await traceDownload() : undefined;
    try {
      const [chooser] = await Promise.all([
        page.waitForEvent("filechooser"),
        press(dialog.getByRole("button", { name: "Choose backup…", exact: true })),
      ]);
      await chooser.setFiles(file);
      await page.waitForURL((url) => url.pathname.startsWith("/w/") && url.pathname !== prior, { timeout: 120000 });
    } finally {
      await finishTrace?.();
    }
    await openDocuments();
    await page.getByRole("button", { name: "Switch workspace: Restored backup", exact: true })
      .waitFor();
    return { url: page.url() };
  },
  async openRecovery({ fileName, anotherFile, workspace = "Travel plans" }) {
    await openWorkspacePicker(workspace);
    await click("Needs attention");
    if (anotherFile) await recoveryItem(anotherFile).waitFor();
    const entry = recoveryItem(fileName);
    await click("Compare versions", "button", entry);
    await entry.getByText(/Your recovery copy/).waitFor();
  },
  async openRevokedRecovery({ workspace, workspaceId, personalWorkspace }) {
    await page.waitForURL((url) => url.pathname === `/w/${personalWorkspace}`);
    await openWorkspacePicker();
    if (await page.getByText(workspace, { exact: true }).count() > 0) {
      throw new Error("the revoked workspace is still selectable");
    }
    await click("Needs attention");
    const named = recoveryItem(workspace);
    const byId = recoveryItem(workspaceId);
    await named.or(byId).getByText("Export unpublished work saved on this device.", { exact: true }).waitFor();
    return { url: page.url(), archiveLabel: await named.count() ? workspace : workspaceId };
  },
  async openRestoredPrivateDraft({ fileName, leaveOpen = false }) {
    await openWorkspacePicker("Restored backup");
    await click("Needs attention");
    const entry = recoveryItem(fileName);
    const control = entry.getByRole("button", { name: "Open private draft", exact: true });
    await control.waitFor();
    if (!leaveOpen) await click("Open private draft", "button", entry);
  },
  async openDocumentActions() {
    const sidebar = page.getByRole("dialog").filter({
      has: page.getByRole("button", { name: /^Switch workspace:/ }),
    });
    if (!desktop && await sidebar.isVisible()) {
      await click("Close", "button", sidebar);
      await sidebar.waitFor({ state: "hidden" });
    }
    await click(desktop ? "Document actions" : "Document", "button");
  },
  async offlineAvailability({ name }) {
    await openOfflineAvailability(name);
  },
  async waitWorkspaceReady({ name, workspace, close = false }) {
    if (workspace) await page.waitForURL((url) => url.pathname === `/w/${workspace}`);
    await openOfflineAvailability(name);
    const dialog = page.getByRole("dialog", { name: "Offline availability", exact: true });
    await dialog.getByText(/Ready offline/).waitFor({ timeout: 240000 });
    if (close) {
      await page.keyboard.press("Escape");
      await dialog.waitFor({ state: "hidden" });
    }
  },
  async download({ name, file, fileName, startsWith = false, deadline = 15000 }) {
    const trace = process.env.KOZO_E2E_TRACE_DOWNLOAD === "1" ? await traceDownload() : undefined;
    const root = fileName ? recoveryItem(fileName) : page;
    const label = startsWith ? new RegExp(`^${name}`) : name;
    try {
      const [download] = await Promise.all([
        page.waitForEvent("download", { timeout: deadline }),
        click(label, "button", root),
      ]);
      await download.saveAs(file);
    } finally {
      await trace?.();
    }
  },
  async crash() {
    const pid = chromeFixturePid();
    const closed = context.waitForEvent("close", { timeout: 10000 });
    process.kill(pid, "SIGKILL");
    await closed;
    await assertExited(pid);
    context = undefined;
    page = undefined;
    quotaSession = undefined;
  },
  async close() {
    await context?.close();
    context = undefined;
    page = undefined;
    quotaSession = undefined;
  },
};

for await (const line of createInterface({ input: process.stdin })) {
  const { action, args } = JSON.parse(line);
  try {
    const result = await actions[action](args);
    process.stdout.write(JSON.stringify({ ok: true, ...result }) + "\n");
  } catch (error) {
    const tree = await page?.locator('[aria-label="Invar Application"]').ariaSnapshot({ timeout: 1000 }).catch(() => "");
    const focus = await page?.evaluate(() => {
      const node = document.activeElement;
      return { id: node?.id, tag: node?.tagName, label: node?.getAttribute("aria-label"),
        editableText: node?.id === "ime" ? node.value : undefined };
    }).catch(() => null);
    process.stdout.write(JSON.stringify({ error: String(error), url: page?.url(), tree, focus, errors,
      warnings: warnings.slice(-16), pickerTrace, downloadTrace, requests: requests.slice(-16) }) + "\n");
  }
}
await actions.close();
