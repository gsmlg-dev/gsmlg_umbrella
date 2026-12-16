// Only accept a drag originating in this Finder. The server rechecks both
// paths and shows the move form before any storage operation is run.
const KnowledgeFinder = {
  mounted() {
    this.controller = new AbortController();
    const { signal } = this.controller;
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
    this.resetDrag();
  },
  destroyed() {
    this.controller.abort();
    this.resetDrag();
  },
};

export default KnowledgeFinder;
