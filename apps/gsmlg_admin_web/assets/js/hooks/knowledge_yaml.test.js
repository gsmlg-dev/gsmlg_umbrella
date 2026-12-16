import assert from "node:assert/strict";
import { test } from "node:test";
import KnowledgeYaml from "./knowledge_yaml.js";

function block(textContent) {
  return {
    textContent,
    isConnected: true,
    ownerDocument: {
      createDocumentFragment: () => ({ children: [], append(child) { this.children.push(child); } }),
      createElement: (name) => ({ name }),
    },
    replaceChildren(fragment) {
      this.tokens = fragment.children.filter((node) => typeof node !== "string");
      this.firstElementChild = this.tokens[0];
      this.textContent = fragment.children.map((child) => child.textContent ?? child).join("");
    },
  };
}

test("YAML highlighting preserves literal text, skips collapsed blocks and follows LiveView patches", async () => {
  const source = 'title: "中文: <b>text</b>"\r\n\r\n# comment\r\nx-extra: [one, two]\r\n';
  let code = block(source);
  const details = Object.assign(new EventTarget(), { open: false, querySelector: () => code });
  const hook = { ...KnowledgeYaml, el: details };
  await hook.mounted();
  assert.equal(code.tokens, undefined);

  details.open = true;
  await hook.onToggle();
  assert.equal(code.textContent, source);
  assert.ok(code.tokens.every((token) => token.name === "span"));
  const style = (text) => code.tokens.find((token) => token.textContent === text).className;
  assert.match(style("title"), /tok-propertyName/);
  assert.match(style('"中文: <b>text</b>"'), /tok-string/);
  assert.match(style("# comment\r"), /tok-comment/);

  const previous = block("stale: data");
  code = previous;
  const pending = hook.updated();
  previous.isConnected = false;
  code = block("next: document");
  await Promise.all([pending, hook.updated()]);
  assert.equal(previous.tokens, undefined);
  assert.equal(code.textContent, "next: document");
  assert.match(style("next"), /tok-propertyName/);
  hook.destroyed();
});
