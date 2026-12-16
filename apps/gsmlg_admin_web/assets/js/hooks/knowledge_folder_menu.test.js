import assert from "node:assert/strict";
import { test } from "node:test";
import KnowledgeFinder, { KnowledgeFolderDialog } from "./knowledge_finder.js";

test("folder menu keys open the native popover, wrap, and leave menu item activation alone", () => {
  let active;
  let open = false;
  const items = Array.from({ length: 5 }, () => ({ focus() { active = this; } }));
  const menu = { matches: () => open, querySelectorAll: () => items };
  const trigger = { click() { open = !open; } };
  const actions = { querySelector: (s) => s === "[role=menu]" ? menu : trigger };
  const el = Object.assign(new EventTarget(), { querySelector: () => null });
  const hook = { ...KnowledgeFinder, el };
  hook.mounted();

  function press(key) {
    const event = Object.assign(new Event("keydown", { cancelable: true }), { key });
    Object.defineProperty(event, "target", {
      value: Object.assign(active, { closest: () => actions }),
    });
    el.dispatchEvent(event);
    return event.defaultPrevented;
  }

  active = trigger;
  assert.ok(press("Enter"));
  assert.ok(open);
  assert.equal(active, items[0]);
  assert.ok(press("ArrowUp"));
  assert.equal(active, items.at(-1));
  assert.ok(press("ArrowDown"));
  assert.equal(active, items[0]);
  assert.ok(press("End"));
  assert.equal(active, items.at(-1));
  assert.ok(press("Home"));
  assert.equal(active, items[0]);
  assert.equal(press("Enter"), false);
  assert.equal(press("Escape"), false);
  hook.destroyed();
  assert.equal(press("ArrowDown"), false);
});

test("folder dialog waits for an in-flight action and returns focus after a folder disappears", () => {
  let busy = true;
  const events = [];
  const el = Object.assign(new EventTarget(), {
    dataset: { trigger: "removed-folder" },
    ownerDocument: {
      getElementById: () => null,
      querySelector: () => ({ focus: () => events.push("current folder") }),
    },
    showModal: () => events.push("modal"),
    getAttribute: () => String(busy),
    querySelector: () => null,
  });
  const hook = { ...KnowledgeFolderDialog, el, pushEvent: (name) => events.push(name) };
  hook.mounted();
  assert.equal(el.dispatchEvent(new Event("cancel", { cancelable: true })), false);
  assert.deepEqual(events, ["modal"]);
  busy = false;
  el.dispatchEvent(new Event("cancel", { cancelable: true }));
  hook.destroyed();
  assert.deepEqual(events, ["modal", "folder_cancel", "current folder"]);
});
