import assert from "node:assert/strict";
import { test } from "node:test";
import KnowledgeDraft, { clearSavedDraft } from "./knowledge_draft.js";

function editor({ key = "user-bundle-file", storage = new Map(), revision = "v1", plain = false } = {}) {
  const win = new EventTarget();
  win.sessionStorage = {
    getItem: (k) => storage.get(k),
    setItem: (k, v) => storage.set(k, v),
    removeItem: (k) => storage.delete(k),
  };
  const doc = Object.assign(new EventTarget(), { defaultView: win });
  const form = Object.assign(new EventTarget(), { dataset: { draftKey: key }, ownerDocument: doc });
  const markdown = {
    text: "original",
    getValue() { return this.text; },
    setValue(text) { this.text = text; },
  };
  const yaml = {
    value: "type: Note",
    getValue() { return this.value; },
    setValue(text) { this.value = text; },
    getAttribute() { return "type: Note"; },
  };
  const filename = { value: "" };
  const options = { hidden: true };
  const message = {};
  const restore = new EventTarget();
  const discard = new EventTarget();
  const status = { dataset: { saved: "saved", unavailable: "unavailable", stale: "stale", leave: "leave", lost: "lost" } };
  const fields = {
    '[name="body"]': markdown,
    '[name="filename"]': filename,
    '[name="frontmatter"]': plain ? null : yaml,
    '[name="revision"]': { value: revision },
    "[data-draft-status]": status,
    "[data-draft-message]": message,
    "[data-draft-options]": options,
    "[data-draft-restore]": restore,
    "[data-draft-discard]": discard,
  };
  form.querySelector = (selector) => fields[selector];
  const hook = { ...KnowledgeDraft, el: form };
  hook.mounted();
  return { hook, form, win, doc, storage, markdown, yaml, filename, options, restore, discard, message };
}

function submittedYaml(form) {
  const formData = new FormData();
  form.dispatchEvent(Object.assign(new Event("formdata"), { formData }));
  return formData.getAll("frontmatter");
}

test("the form submits the live Code Engine buffer, including an intentional clear", () => {
  const { form, yaml, hook } = editor();
  yaml.setValue('title: "笔记: <b>"\n# keep\n');
  assert.deepEqual(submittedYaml(form), [yaml.getValue()]);
  yaml.setValue("");
  assert.deepEqual(submittedYaml(form), [""]);
  hook.destroyed();
  assert.deepEqual(submittedYaml(form), []);

  const text = editor({ plain: true });
  assert.deepEqual(submittedYaml(text.form), []);
  text.hook.destroyed();
});

test("a draft restored before the YAML editor loads becomes its initial value", () => {
  const first = editor();
  first.yaml.setValue("type: Note\n# restored");
  first.form.dispatchEvent(new Event("input"));
  first.hook.destroyed();

  const next = editor(first);
  let initial = "type: Note";
  const loading = {
    getAttribute: () => initial,
    setAttribute(name, value) {
      assert.equal(name, "value");
      initial = value;
    },
  };
  const query = next.form.querySelector;
  next.form.querySelector = (selector) => selector === '[name="frontmatter"]' ? loading : query(selector);
  assert.deepEqual(submittedYaml(next.form), ["type: Note"]);
  next.restore.dispatchEvent(new Event("click"));
  assert.equal(initial, first.yaml.getValue());
  assert.deepEqual(submittedYaml(next.form), [initial]);
  next.hook.destroyed();
});

test("a tab keeps exact Markdown, YAML and filename through navigation and patching", () => {
  const first = editor();
  first.markdown.text = "中文\n\n## Unsent\n";
  first.yaml.value += "\n# keep comment\n";
  first.filename.value = "test.md";
  first.form.dispatchEvent(new Event("input"));
  first.hook.beforeUpdate();
  first.markdown.text = "original";
  first.hook.updated();
  assert.equal(first.markdown.text, "中文\n\n## Unsent\n");
  first.hook.destroyed();
  const second = editor(first);
  assert.equal(second.options.hidden, false);
  second.restore.dispatchEvent(new Event("click"));
  assert.equal(second.markdown.text, first.markdown.text);
  assert.equal(second.yaml.value, first.yaml.value);
  assert.deepEqual(submittedYaml(second.form), [first.yaml.value]);
  assert.equal(second.filename.value, "test.md");
  const foreign = editor({ storage: first.storage, key: "another-file" });
  assert.equal(foreign.options.hidden, true);
  second.hook.destroyed();
  foreign.hook.destroyed();
  clearSavedDraft(second.win, "user-bundle-file");
  assert.equal(first.storage.size, 0);
});

test("a stale draft requires review and never replaces the hidden revision", () => {
  const first = editor();
  first.markdown.text = "stale text";
  first.form.dispatchEvent(new Event("change"));
  first.hook.destroyed();
  const next = editor({ storage: first.storage, revision: "v2" });
  next.win.confirm = (question) => { assert.equal(question, "stale"); return false; };
  next.restore.dispatchEvent(new Event("click"));
  assert.equal(next.markdown.text, "original");
  next.win.confirm = () => true;
  next.restore.dispatchEvent(new Event("click"));
  assert.equal(next.markdown.text, "stale text");
  assert.equal(next.form.querySelector('[name="revision"]').value, "v2");
  next.hook.destroyed();
});

test("a full browser store still warns on leaving and detaches listeners on destruction", () => {
  const current = editor();
  current.win.sessionStorage.setItem = () => { throw new Error("full"); };
  current.markdown.text = "pending";
  current.form.dispatchEvent(new Event("input"));
  const leave = () => current.win.dispatchEvent(new Event("beforeunload", { cancelable: true }));
  assert.equal(leave(), false);
  assert.equal(current.message.textContent, "unavailable");
  current.hook.destroyed();
  assert.equal(leave(), true);
});
