import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const component = new URL("../../lib/gsmlg/admin_web/components/admin_navigation.ex", import.meta.url);
const [, bootstrap] = readFileSync(component, "utf8").match(/<script [^>]*data-sidebar-key[^>]*>([\s\S]*?)<\/script>/);

function parseSidebar(preference) {
  const script = { dataset: { sidebarKey: "test-sidebar" }, parentElement: {} };
  let observer;
  runInNewContext(bootstrap, {
    document: { currentScript: script },
    localStorage: {
      getItem(key) {
        if (key !== script.dataset.sidebarKey) return null;
        if (preference instanceof Error) throw preference;
        return preference;
      },
    },
    MutationObserver: class {
      constructor(callback) { this.callback = callback; }
      observe(parent) {
        assert.equal(parent, script.parentElement);
        observer = this;
      }
      disconnect() { observer = null; }
    },
  });

  // The browser may paint between the opening nav tag and the toggle at its end.
  const toggle = { setAttribute(name, value) { this[name] = value; } };
  const menu = {
    dataset: { collapsed: "false", expandLabel: "Expand navigation" },
    querySelector: () => null,
  };
  script.nextElementSibling = menu;
  observer?.callback();
  const initial = menu.dataset.collapsed;
  menu.querySelector = (selector) => selector === "[data-left-menu-toggle]" ? toggle : null;
  observer?.callback();
  assert.ok(!observer, "leave subsequent clicks and patches to DuskmoonLeftMenu");
  return { initial, toggle };
}

test("applies the saved narrow width before parsing the toggle and labels it for expansion", () => {
  const { initial, toggle } = parseSidebar("true");
  assert.equal(initial, "true");
  assert.equal(toggle["aria-expanded"], "false");
  assert.equal(toggle["aria-label"], "Expand navigation");
  assert.equal(toggle.title, toggle["aria-label"]);
});

test("keeps server defaults when expanded, unset, invalid or storage is unavailable", () => {
  for (const value of ["false", null, "1", new Error("storage disabled")]) {
    const { initial, toggle } = parseSidebar(value);
    assert.equal(initial, "false");
    assert.equal(toggle["aria-expanded"], undefined);
  }
});
