import assert from "node:assert/strict";
import { test } from "node:test";
import KnowledgeDraft, { clearSavedDraft } from "./knowledge_draft.js";

function editor({ key = "user-bundle-file", storage = new Map(), revision = "v1", plain = false, body = "original" } = {}) {
  const win = new EventTarget();
  win.sessionStorage = {
    getItem: (k) => storage.get(k),
    setItem: (k, v) => storage.set(k, v),
    removeItem: (k) => storage.delete(k),
  };
  const doc = Object.assign(new EventTarget(), { defaultView: win });
  const form = Object.assign(new EventTarget(), { dataset: { draftKey: key }, ownerDocument: doc });
  const classes = new Set();
  form.classList = { contains: (name) => classes.has(name) };
  let observer;
  win.MutationObserver = class {
    constructor(callback) { this.callback = callback; observer = this; }
    observe() {}
    disconnect() { this.disconnected = true; }
  };
  const markdown = {
    text: body,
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
  form.children = [status, markdown, yaml, filename];
  for (const child of form.children) child.hasAttribute = (name) => child === status && name === "data-draft-status";
  const loading = (active) => {
    if (active) classes.add("phx-submit-loading");
    else classes.delete("phx-submit-loading");
    if (!observer?.disconnected) observer?.callback();
  };
  const hook = { ...KnowledgeDraft, el: form };
  hook.mounted();
  return { hook, form, win, doc, storage, markdown, yaml, filename, options, restore, discard, message, loading };
}

function submittedYaml(form) {
  const formData = new FormData();
  form.dispatchEvent(Object.assign(new Event("formdata"), { formData }));
  return formData.getAll("frontmatter");
}

function submit(form) {
  form.dispatchEvent(new Event("submit"));
  const formData = new FormData();
  form.dispatchEvent(Object.assign(new Event("formdata"), { formData }));
  return formData.get("draft_snapshot");
}

function acknowledge(current, snapshot, key = current.form.dataset.draftKey) {
  clearSavedDraft(current.win, key, snapshot);
  current.win.dispatchEvent(Object.assign(new Event("phx:knowledge-draft-saved"), {
    detail: { key, snapshot },
  }));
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

test("drafts saved before snapshot acknowledgements remain restorable", () => {
  const first = editor();
  first.markdown.text = "legacy unsaved draft";
  first.form.dispatchEvent(new Event("input"));
  first.hook.destroyed();
  const [key, serialized] = [...first.storage.entries()][0];
  const legacy = JSON.parse(serialized);
  delete legacy.snapshot;
  first.storage.set(key, JSON.stringify(legacy));

  const next = editor(first);
  assert.equal(next.options.hidden, false);
  next.restore.dispatchEvent(new Event("click"));
  assert.equal(next.markdown.text, "legacy unsaved draft");
  const snapshot = submit(next.form);
  next.hook.destroyed();
  acknowledge(next, snapshot);
  assert.equal(first.storage.size, 0);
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
  second.hook.discard();
  assert.equal(first.storage.size, 0);
});

for (const revision of ["v1", ""]) {
  const operation = revision ? "edit" : "create";

  test(`${operation} acknowledgement preserves Markdown, YAML and filename typed after submit`, () => {
    const current = editor({ revision });
    current.markdown.text = "submitted body";
    current.filename.value = "submitted.md";
    current.form.dispatchEvent(new Event("input"));
    const snapshot = submit(current.form);

    current.markdown.text = "submitted body plus unsent text";
    current.yaml.value += "\n# unsent YAML";
    current.filename.value = "unsent.md";
    current.form.dispatchEvent(new Event("change"));
    current.hook.beforeUpdate();
    current.hook.destroyed();
    acknowledge(current, snapshot);

    assert.equal(current.storage.size, 1, "a success must not delete the newer local buffer");
    const next = editor({ storage: current.storage, revision: revision ? "v2" : "", body: "submitted body" });
    next.win.confirm = () => true;
    assert.equal(next.options.hidden, false);
    next.restore.dispatchEvent(new Event("click"));
    assert.equal(next.markdown.text, current.markdown.text);
    assert.equal(next.yaml.value, current.yaml.value);
    assert.equal(next.filename.value, "unsent.md");
    next.hook.destroyed();
  });

  test(`${operation} acknowledgement clears only the submitted snapshot after navigation`, () => {
    const current = editor({ revision });
    current.markdown.text = "submitted";
    current.form.dispatchEvent(new Event("input"));
    const snapshot = submit(current.form);
    assert.equal(typeof snapshot, "string");
    assert.ok(snapshot.length > 0 && snapshot.length <= 128);
    current.hook.destroyed();
    acknowledge(current, snapshot);
    assert.equal(current.storage.size, 0);
  });
}

test("reverting to the original text during a save still keeps a draft against the submitted version", () => {
  const current = editor();
  current.markdown.text = "submitted intermediate version";
  current.form.dispatchEvent(new Event("input"));
  const snapshot = submit(current.form);
  current.markdown.text = "original";
  current.form.dispatchEvent(new Event("input"));
  current.hook.destroyed();
  acknowledge(current, snapshot);
  assert.equal(current.storage.size, 1);
  assert.equal(JSON.parse([...current.storage.values()][0]).fields.body, "original");
});

test("a failed response keeps the draft and a retry acknowledgement cannot clear later changes", () => {
  const current = editor();
  current.markdown.text = "retry this snapshot";
  current.form.dispatchEvent(new Event("input"));
  const snapshot = submit(current.form);
  current.hook.beforeUpdate();
  current.markdown.text = "server-rendered old value";
  current.hook.updated();
  assert.equal(current.markdown.text, "retry this snapshot");
  assert.equal(submit(current.form), snapshot, "retrying unchanged input retains its identity");
  current.markdown.text = "later local change";
  current.form.dispatchEvent(new Event("input"));
  current.hook.destroyed();
  acknowledge(current, snapshot);
  assert.equal(current.storage.size, 1);
  assert.equal(JSON.parse([...current.storage.values()][0]).fields.body, "later local change");
});

test("an acknowledgement before destruction retires the in-memory snapshot without suppressing new edits", () => {
  const current = editor();
  current.markdown.text = "saved";
  current.form.dispatchEvent(new Event("input"));
  const snapshot = submit(current.form);
  acknowledge(current, snapshot);
  current.hook.beforeUpdate();
  assert.equal(current.storage.size, 0, "a later lifecycle callback must not resurrect saved input");
  current.markdown.text = "changed after acknowledgement";
  current.form.dispatchEvent(new Event("input"));
  current.hook.destroyed();
  assert.equal(JSON.parse([...current.storage.values()][0]).fields.body, current.markdown.text);
});

test("missing, invalid and unrelated acknowledgements never discard a draft", () => {
  const current = editor();
  current.markdown.text = "keep";
  current.form.dispatchEvent(new Event("input"));
  const snapshot = submit(current.form);
  current.hook.destroyed();
  for (const value of [undefined, null, "", {}, "another-snapshot"]) {
    acknowledge(current, value);
    assert.equal(current.storage.size, 1);
  }
  acknowledge(current, snapshot, "another-user-or-file");
  assert.equal(current.storage.size, 1);
  acknowledge(current, snapshot);
  assert.equal(current.storage.size, 0);
});

test("LiveView submission locks both custom editors until the reply even when draft storage fails", () => {
  const current = editor();
  current.win.sessionStorage.setItem = () => { throw new Error("full"); };
  current.markdown.text = "save these bytes";
  current.form.dispatchEvent(new Event("input"));
  current.loading(true);
  assert.equal(current.markdown.inert, true);
  assert.equal(current.yaml.inert, true);
  assert.equal(typeof submit(current.form), "string", "inert controls remain serializable");
  assert.deepEqual(submittedYaml(current.form), [current.yaml.getValue()]);

  current.hook.beforeUpdate();
  current.hook.updated();
  assert.equal(current.markdown.inert, true);
  current.loading(false); // A failed reply also removes LiveView's loading class.
  assert.equal(current.markdown.inert, false);
  assert.equal(current.yaml.inert, false);
  current.hook.destroyed();
  current.loading(true);
  assert.equal(current.markdown.inert, false, "destruction disconnects the loading observer");
});

test("a stale draft requires review and never replaces the hidden revision", () => {
  const first = editor();
  first.markdown.text = "stale text";
  first.form.dispatchEvent(new Event("change"));
  first.hook.destroyed();
  const next = editor({ storage: first.storage, revision: "v2" });
  next.loading(true);
  next.loading(false);
  assert.equal(next.markdown.inert, true, "a loading change must not unlock an offered draft");
  next.win.confirm = (question) => { assert.equal(question, "stale"); return false; };
  next.restore.dispatchEvent(new Event("click"));
  assert.equal(next.markdown.text, "original");
  next.win.confirm = () => true;
  next.restore.dispatchEvent(new Event("click"));
  assert.equal(next.markdown.text, "stale text");
  assert.equal(next.markdown.inert, false);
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
