export const KnowledgeFolderDialog = {
  mounted() {
    this.opener = this.el.ownerDocument.activeElement;
    this.el.addEventListener("cancel", (event) => {
      event.preventDefault();
      if (this.el.getAttribute("aria-busy") !== "true") {
        this.pushEvent(this.el.dataset.cancelEvent || "folder_cancel", {});
      }
    });
    this.el.showModal();
    this.el.querySelector("input[name=destination]")?.select();
  },
  destroyed() {
    const doc = this.el.ownerDocument;
    if (!this.el.dataset.trigger) {
      this.opener?.focus({ preventScroll: true });
      return;
    }
    const trigger = doc.getElementById(this.el.dataset.trigger);
    (trigger || doc.querySelector("#knowledge-sidebar a[aria-current]"))?.focus();
  },
};

function navigateFolderMenu(event) {
  const activate = event.key === "Enter" || event.key === " ";
  if (!activate && !["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)) return;
  const actions = event.target.closest(".knowledge-folder-actions");
  if (!actions) return;
  const menu = actions.querySelector("[role=menu]");
  const open = menu.matches(":popover-open");
  if (activate && open) return;
  const items = [...menu.querySelectorAll("[role=menuitem]")];
  event.preventDefault();
  if (!open) actions.querySelector(".knowledge-folder-trigger").click();
  const index = items.indexOf(event.target);
  if (activate || event.key === "Home") items[0].focus();
  if (event.key === "End") items.at(-1).focus();
  if (event.key === "ArrowDown") items[(index + 1) % items.length].focus();
  if (event.key === "ArrowUp") items[index > 0 ? index - 1 : items.length - 1].focus();
}

function syncListing(hook) {
  const { filePage, folderPage } = hook.el.dataset ?? {};
  if (filePage !== hook.filePage) {
    const files = hook.el.querySelector(".knowledge-finder > :is(.data-grid-viewport, .knowledge-icons)");
    if (files) files.scrollTop = 0;
    hook.filePage = filePage;
  }
  if (folderPage !== hook.folderPage) {
    const folders = hook.el.querySelector("#knowledge-directory");
    if (folders) folders.scrollTop = 0;
    hook.folderPage = folderPage;
  }
  const checkbox = hook.el.querySelector("input#knowledge-select-page");
  if (checkbox) checkbox.indeterminate = checkbox.getAttribute("aria-checked") === "mixed";
}

// Only accept a drag originating in this Finder. The server rechecks both
// paths and shows the move form before any storage operation is run.
const KnowledgeFinder = {
  mounted() {
    syncListing(this);
    this.controller = new AbortController();
    const { signal } = this.controller;
    this.el.addEventListener("keydown", navigateFolderMenu, { signal });
    const highlight = (target) => {
      if (this.target === target) return;
      this.target?.removeAttribute("data-drag-over");
      this.target = target;
      this.target?.setAttribute("data-drag-over", "");
    };
    this.resetDrag = () => {
      highlight(null);
      this.source = null;
    };

    this.el.addEventListener("dragstart", (event) => {
      this.source = event.target.closest("[data-drag-path]")?.dataset.dragPath;
      if (!this.source) return;
      event.dataTransfer.effectAllowed = "move";
      event.dataTransfer.setData("text/plain", this.source);
    }, { signal });

    this.el.addEventListener("dragover", (event) => {
      if (!this.source) return;
      const folder = event.target.closest("[data-drop-path]");
      if (!folder || this.source === folder.dataset.dropPath) return highlight(null);
      event.preventDefault();
      event.dataTransfer.dropEffect = "move";
      highlight(folder);
    }, { signal });

    this.el.addEventListener("dragleave", (event) => {
      if (!this.target?.contains(event.relatedTarget)) highlight(null);
    }, { signal });

    this.el.addEventListener("drop", (event) => {
      const folder = event.target.closest("[data-drop-path]");
      if (!folder || !this.source) return;
      event.preventDefault();
      this.pushEvent("finder_drop", { source: this.source, destination: folder.dataset.dropPath });
      this.resetDrag();
    }, { signal });

    this.el.addEventListener("dragend", this.resetDrag, { signal });
  },
  updated() {
    syncListing(this);
    this.resetDrag();
  },
  destroyed() {
    this.controller.abort();
    this.resetDrag();
  },
};

export default KnowledgeFinder;
