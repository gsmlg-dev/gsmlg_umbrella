const storageKey = (key) => "gao-knowledge:draft:v1:" + key;

export function clearSavedDraft(win, key) {
  try {
    win.sessionStorage.removeItem(storageKey(key));
    return true;
  } catch {
    return false;
  }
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

    // LiveView serializes FormData. Code Engine exposes its buffer via getValue().
    this.el.addEventListener("formdata", (event) => {
      const yaml = this.el.querySelector('[name="frontmatter"]');
      if (yaml) event.formData.set("frontmatter", inputValue(yaml));
    }, { signal });

    const changed = () => {
      if (this.pending) return;
      this.latest = values(this.el);
      clearTimeout(this.timer);
      this.timer = setTimeout(() => this.persist(), 300);
    };
    this.el.addEventListener("input", changed, { signal });
    this.el.addEventListener("change", changed, { signal });
    this.el.addEventListener("submit", () => this.persist(), { signal });

    this.el.querySelector("[data-draft-discard]").addEventListener("click", () => {
      if (this.win.confirm(this.labels.discard)) this.discard();
    }, { signal });

    this.el.querySelector("[data-draft-restore]").addEventListener("click", () => {
      const draft = this.pending;
      if (!draft || (draft.revision !== this.revision && !this.win.confirm(this.labels.stale))) return;
      this.offer(null);
      this.latest = draft.fields;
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
  },

  initDraft() {
    this.key = this.el.dataset.draftKey;
    this.revision = this.el.querySelector('[name="revision"]')?.value ?? "";
    this.labels = this.el.querySelector("[data-draft-status]").dataset;
    this.message = this.el.querySelector("[data-draft-message]");
    this.message.textContent = "";
    this.initial = values(this.el);
    this.latest = null;
    this.offer(null);
    try {
      const draft = JSON.parse(this.win.sessionStorage.getItem(storageKey(this.key)) ?? "null");
      if (draft && typeof draft.revision === "string" &&
          Object.keys(this.initial).every((key) => typeof draft.fields?.[key] === "string")) {
        if (same(draft.fields, this.initial)) clearSavedDraft(this.win, this.key);
        else this.offer(draft);
      }
    } catch {
      this.message.textContent = this.labels.unavailable;
    }
  },

  offer(draft) {
    this.pending = draft;
    this.el.querySelector("[data-draft-options]").hidden = !draft;
    for (const child of this.el.children ?? []) {
      if (!child.hasAttribute("data-draft-status")) child.inert = !!draft;
    }
  },

  dirty() {
    return this.latest && !same(this.initial, this.latest);
  },

  persist() {
    clearTimeout(this.timer);
    if (!this.latest) return true;
    if (!this.dirty()) return this.discard();
    try {
      const data = { revision: this.revision, fields: this.latest };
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
    this.offer(null);
    const cleared = clearSavedDraft(this.win, this.key);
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
  },

  destroyed() {
    this.controller.abort();
    this.persist();
  },
};

export default KnowledgeDraft;
