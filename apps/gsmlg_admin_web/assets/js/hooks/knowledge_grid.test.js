import assert from "node:assert/strict";
import { test } from "node:test";
import KnowledgeFinder, { KnowledgeFolderDialog } from "./knowledge_finder.js";

test("the page checkbox reflects partial selection across LiveView patches", () => {
  let checked = "mixed";
  const checkbox = { getAttribute: (name) => name === "aria-checked" && checked };
  const el = Object.assign(new EventTarget(), {
    dataset: {},
    querySelector: (selector) => selector === "input#knowledge-select-page" ? checkbox : null,
  });
  const hook = { ...KnowledgeFinder, el };
  hook.mounted();
  assert.equal(checkbox.indeterminate, true);
  for (checked of ["true", "mixed", "false"]) {
    hook.updated();
    assert.equal(checkbox.indeterminate, checked === "mixed");
  }
  el.querySelector = () => null;
  hook.updated();
  hook.destroyed();
});

test("paging resets only the scrolled pane that changed", () => {
  const folders = { scrollTop: 0 };
  const files = { scrollTop: 0 };
  const el = Object.assign(new EventTarget(), {
    dataset: { folderPage: "a", filePage: "1" },
    querySelector(selector) {
      if (selector === "#knowledge-directory") return folders;
      if (selector.includes(".data-grid-viewport")) return files;
      return null;
    },
  });
  const hook = { ...KnowledgeFinder, el };
  hook.mounted();
  folders.scrollTop = 100;
  files.scrollTop = 500;
  hook.updated();
  assert.equal(files.scrollTop, 500);
  el.dataset.filePage = "2";
  hook.updated();
  assert.equal(files.scrollTop, 0);
  assert.equal(folders.scrollTop, 100);
  files.scrollTop = 400;
  el.dataset.folderPage = "b";
  hook.updated();
  assert.equal(files.scrollTop, 400);
  assert.equal(folders.scrollTop, 0);
  hook.destroyed();
});

test("Escape cancels only the active file dialog and restores focus to its opener", () => {
  let focused = false;
  let busy = true;
  const events = [];
  const el = Object.assign(new EventTarget(), {
    dataset: { cancelEvent: "finder_cancel" },
    ownerDocument: { activeElement: { focus() { focused = true; } } },
    getAttribute: (name) => name === "aria-busy" && String(busy),
    querySelector: () => null,
    showModal() {},
  });
  const hook = { ...KnowledgeFolderDialog, el, pushEvent: (event) => events.push(event) };
  hook.mounted();
  assert.equal(el.dispatchEvent(new Event("cancel", { cancelable: true })), false);
  assert.deepEqual(events, []);
  busy = false;
  el.dispatchEvent(new Event("cancel", { cancelable: true }));
  assert.deepEqual(events, ["finder_cancel"]);
  hook.destroyed();
  assert.equal(focused, true);
});
