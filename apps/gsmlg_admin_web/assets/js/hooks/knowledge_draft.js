const storageKey = (key) => "gao-knowledge:draft:v1:" + key;

function removeDraft(win, key) {
  try {
    win.sessionStorage.removeItem(storageKey(key));
    return true;
  } catch {
    return false;
  }
}

// A save acknowledges one submitted buffer, not every later draft at this path.
export function clearSavedDraft(win, key, snapshot) {
  if (typeof snapshot !== "string" || !snapshot || snapshot.length > 128) return false;
  try {
    const draft = JSON.parse(win.sessionStorage.getItem(storageKey(key)) ?? "null");
    return draft?.snapshot === snapshot && removeDraft(win, key);
  } catch {
    return false;
  }
}

function newSnapshot() {
  return Array.from(crypto.getRandomValues(new Uint32Array(4)), (n) => n.toString(16).padStart(8, "0")).join("");
}

function inputValue(input) {
  // While a custom element is loading, only its initial attribute is available.
  return input?.getValue?.() ?? input?.value ?? input?.getAttribute("value") ?? "";
}

function values(form) {
  return {
    body: inputValue(form.querySelector('[name="body"]')),
    frontmatter: inputValue(form.querySelector('[name="frontmatter"]')),
    filename: form.querySelector('[name="filename"]')?.value ?? "",
  };
}

function fill(form, fields) {
  for (const name of ["body", "frontmatter", "filename"]) {
    const input = form.querySelector('[name="' + name + '"]');
    if (!input) continue;
    const value = fields[name];
    if (inputValue(input) === value) continue;
    if (input.setValue) input.setValue(value);
    else if ("value" in input) input.value = value;
    else input.setAttribute("value", value);
  }
}

function same(left, right) {
  return left.body === right.body && left.frontmatter === right.frontmatter && left.filename === right.filename;
}

const KnowledgeDraft = {
  mounted() {
    this.win = this.el.ownerDocument.defaultView;
    this.controller = new AbortController();
    const { signal } = this.controller;
    if (this.el.querySelector("el-dm-code-engine")) {
      import("@duskmoon-dev/elements/code-engine").then(({ registerCodeEngine }) => registerCodeEngine());
    }
    this.initDraft();
    // LiveView only locks native inputs. Inert also covers both shadow editors,
    // without excluding their values from FormData when browser storage is full.
    this.loadingObserver = new this.win.MutationObserver(() => this.syncInert());
    this.loadingObserver.observe(this.el, { attributes: true, attributeFilter: ["class"] });

    // LiveView serializes FormData. Code Engine exposes its buffer via getValue().
    this.el.addEventListener("formdata", (event) => {
      const yaml = this.el.querySelector('[name="frontmatter"]');
      if (yaml) event.formData.set("frontmatter", inputValue(yaml));
      if (this.pending) return;
      const snapshot = this.capture();
      this.submitted = { snapshot, fields: this.latest };
      event.formData.set("draft_snapshot", snapshot);
      this.persist();
    }, { signal });

    const changed = () => {
      if (this.pending) return;
      this.capture();
      clearTimeout(this.timer);
      this.timer = setTimeout(() => this.persist(), 300);
    };
    this.el.addEventListener("input", changed, { signal });
    this.el.addEventListener("change", changed, { signal });

    this.el.querySelector("[data-draft-discard]").addEventListener("click", () => {
      if (this.win.confirm(this.labels.discard)) this.discard();
    }, { signal });

    this.el.querySelector("[data-draft-restore]").addEventListener("click", () => {
      const draft = this.pending;
      if (!draft || (draft.revision !== this.revision && !this.win.confirm(this.labels.stale))) return;
      this.offer(null);
      this.latest = { ...draft.fields };
      this.snapshot = newSnapshot();
      if (this.latest.frontmatter && !this.el.querySelector('[name="frontmatter"]')) {
        this.latest.body = "---\n" + this.latest.frontmatter.replace(/\n?$/, "\n") + "---\n" + this.latest.body;
        this.latest.frontmatter = "";
      }
      fill(this.el, this.latest);
      this.persist();
    }, { signal });

    this.el.ownerDocument.addEventListener("click", (event) => this.guard(event), { capture: true, signal });
    this.win.addEventListener("beforeunload", (event) => {
      if (!this.dirty()) return;
      this.persist();
      event.preventDefault();
      event.returnValue = true;
    }, { signal });
    this.win.addEventListener("pagehide", () => this.persist(), { signal });
    this.win.addEventListener("phx:knowledge-draft-saved", ({ detail }) => this.acknowledge(detail), { signal });
  },

  initDraft() {
    this.key = this.el.dataset.draftKey;
    this.revision = this.el.querySelector('[name="revision"]')?.value ?? "";
    this.labels = this.el.querySelector("[data-draft-status]").dataset;
    this.message = this.el.querySelector("[data-draft-message]");
    this.message.textContent = "";
    this.initial = values(this.el);
    this.latest = null;
    this.snapshot = null;
    this.submitted = null;
    this.offer(null);
    try {
      const draft = JSON.parse(this.win.sessionStorage.getItem(storageKey(this.key)) ?? "null");
      if (draft && typeof draft.revision === "string" &&
          Object.keys(this.initial).every((key) => typeof draft.fields?.[key] === "string")) {
        if (same(draft.fields, this.initial)) removeDraft(this.win, this.key);
        else this.offer(draft);
      }
    } catch {
      this.message.textContent = this.labels.unavailable;
    }
  },

  offer(draft) {
    this.pending = draft;
    this.el.querySelector("[data-draft-options]").hidden = !draft;
    this.syncInert();
  },

  syncInert() {
    const inert = !!this.pending || this.el.classList.contains("phx-submit-loading");
    for (const child of this.el.children ?? []) {
      if (!child.hasAttribute("data-draft-status")) child.inert = inert;
    }
  },

  dirty() {
    // Reverting to the original text while a different version is being saved
    // is still an unsaved edit against that submitted version.
    return this.latest && (!same(this.initial, this.latest) ||
      (this.submitted && !same(this.submitted.fields, this.latest)));
  },

  capture() {
    const fields = values(this.el);
    if (!this.latest || !same(this.latest, fields)) {
      this.latest = fields;
      this.snapshot = newSnapshot();
    }
    return this.snapshot;
  },

  acknowledge({ key, snapshot }) {
    if (key !== this.key || !snapshot || snapshot !== this.submitted?.snapshot) return;
    this.initial = this.submitted.fields;
    this.submitted = null;
    if (snapshot === this.snapshot) {
      this.latest = null;
      this.snapshot = null;
      this.message.textContent = "";
    }
    this.persist();
  },

  persist() {
    clearTimeout(this.timer);
    if (!this.latest) return true;
    if (!this.dirty()) {
      const cleared = removeDraft(this.win, this.key);
      this.message.textContent = cleared ? "" : this.labels.unavailable;
      return cleared;
    }
    try {
      const data = { revision: this.revision, fields: this.latest, snapshot: this.snapshot };
      this.win.sessionStorage.setItem(storageKey(this.key), JSON.stringify(data));
      this.message.textContent = this.labels.saved;
      return true;
    } catch {
      this.message.textContent = this.labels.unavailable;
      return false;
    }
  },

  discard() {
    clearTimeout(this.timer);
    this.latest = null;
    this.snapshot = null;
    this.submitted = null;
    this.offer(null);
    const cleared = removeDraft(this.win, this.key);
    this.message.textContent = cleared ? "" : this.labels.unavailable;
    return cleared;
  },

  guard(event) {
    if (!this.dirty() || event.defaultPrevented || event.metaKey || event.ctrlKey || event.shiftKey) return;
    const trigger = event.target.closest('a[href], [phx-click="panel"], [phx-click="read"]');
    if (!trigger || trigger.target === "_blank" || trigger.hasAttribute("download")) return;
    const discard = trigger.getAttribute("phx-click") === "read";
    const question = discard ? this.labels.discard : (this.persist() ? this.labels.leave : this.labels.lost);
    if (!this.win.confirm(question)) {
      event.preventDefault();
      event.stopImmediatePropagation();
    } else if (discard) {
      this.discard();
    }
  },

  beforeUpdate() {
    this.persist();
  },

  updated() {
    if (this.el.dataset.draftKey !== this.key) this.initDraft();
    else if (this.latest) fill(this.el, this.latest);
    else if (this.pending) this.offer(this.pending);
    this.syncInert();
  },

  destroyed() {
    this.loadingObserver.disconnect();
    this.controller.abort();
    this.persist();
  },
};

export default KnowledgeDraft;
