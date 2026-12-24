import assert from "node:assert/strict";
import { test } from "node:test";

const media = new EventTarget();
const saved = new Map();
const storage = { getItem: key => saved.get(key), setItem: (key, value) => saved.set(key, value) };
globalThis.window = Object.assign(new EventTarget(), {
  matchMedia: () => media,
  location: { href: "http://localhost/" },
  localStorage: storage,
  sessionStorage: storage,
});
Object.defineProperty(globalThis, "localStorage", { configurable: true, value: storage });
globalThis.requestAnimationFrame = callback => callback();

const { startSocket } = await import("../../assets/js/user_socket.js");
let theme;
globalThis.document = {
  querySelector: () => ({ getAttribute: () => "test" }),
  documentElement: { setAttribute: (key, value) => { if (key === "data-theme") theme = value; } },
};

for (const page of ["controller", "disconnected LiveView", "connected LiveView"]) {
  test(`theme selection on a ${page}`, () => {
    const connected = page === "connected LiveView";
    const owner = page === "controller" ? null : {
      classList: { contains: name => connected && name === "phx-connected" },
    };
    const radio = Object.assign(new EventTarget(), { value: "moonlight" });
    const events = [];
    const el = {
      dataset: {},
      open: true,
      closest: selector => selector === "[data-phx-session]" ? owner : null,
      querySelectorAll: () => [radio],
      removeAttribute: key => { if (key === "open") el.open = false; },
    };
    const hook = startSocket().hooks.ThemeSwitcher;
    const context = { el, pushEvent: (...args) => events.push(args) };
    saved.set("theme", "default");
    hook.mounted.call(context);
    assert.equal(theme, "sunshine");
    radio.dispatchEvent(new Event("change"));
    assert.equal(theme, "moonlight");
    assert.equal(saved.get("theme"), "moonlight");
    assert.equal(el.open, false);
    assert.deepEqual(events, connected ? [["theme_changed", { theme: "moonlight" }]] : []);

    hook.destroyed.call(context);
    saved.clear();
    radio.dispatchEvent(new Event("change"));
    assert.equal(saved.has("theme"), false);
  });
}
