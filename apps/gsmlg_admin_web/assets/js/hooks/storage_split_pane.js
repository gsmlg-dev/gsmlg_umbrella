const MIN_CONTENT_WIDTH = 320;
const KEYBOARD_STEP = 16;

const splitPane = {
  mounted() {
    this.widthProperty = `--${this.pane}-tree-width`;
    this.preferredWidth = this.readPreferredWidth();
    this.drag = null;
    this.desktop = window.matchMedia("(min-width: 1024px)");
    this.onBreakpointChange = () => this.syncWidth();
    this.desktop.addEventListener("change", this.onBreakpointChange);
    this.resizeObserver = new ResizeObserver(() => this.syncWidth());
    this.resizeObserver.observe(this.el);
    this.bindSplitter();
    this.syncWidth();
  },

  updated() {
    this.bindSplitter();
    this.syncWidth();
  },

  destroyed() {
    this.stopDragging();
    this.unbindSplitter();
    this.resizeObserver.disconnect();
    this.desktop.removeEventListener("change", this.onBreakpointChange);
  },

  bindSplitter() {
    const splitter = this.el.querySelector(`[data-${this.pane}-splitter]`);
    if (splitter === this.splitter) return;
    this.stopDragging();
    this.unbindSplitter();
    this.splitter = splitter;
    if (!splitter) return;

    this.splitterListeners = {
      pointerdown: (event) => {
        if (!this.desktop.matches || !event.isPrimary || event.button !== 0 || this.drag) return;
        event.preventDefault();
        splitter.focus();
        this.drag = {
          pointerId: event.pointerId,
          x: event.clientX,
          width: this.currentWidth,
          previousPreference: this.preferredWidth,
        };
        splitter.setPointerCapture(event.pointerId);
        this.el.classList.add("is-resizing");
      },
      pointermove: (event) => {
        if (!this.drag || event.pointerId !== this.drag.pointerId) return;
        this.setUserWidth(this.drag.width + event.clientX - this.drag.x);
      },
      pointerup: (event) => this.stopDragging(event),
      pointercancel: (event) => this.stopDragging(event),
      lostpointercapture: (event) => this.stopDragging(event),
      keydown: (event) => {
        if (!this.desktop.matches) return;
        const { min, max } = this.widthBounds();
        let width;
        switch (event.key) {
          case "ArrowLeft": width = this.currentWidth - KEYBOARD_STEP; break;
          case "ArrowRight": width = this.currentWidth + KEYBOARD_STEP; break;
          case "Home": width = min; break;
          case "End": width = max; break;
          default: return;
        }
        event.preventDefault();
        this.setUserWidth(width);
        this.savePreferredWidth();
      },
    };
    if (this.preferenceKey) {
      this.splitterListeners.dblclick = () => {
        if (!this.desktop.matches) return;
        this.preferredWidth = null;
        this.syncWidth();
        this.savePreferredWidth();
      };
    }
    for (const [type, listener] of Object.entries(this.splitterListeners)) {
      splitter.addEventListener(type, listener);
    }
  },

  unbindSplitter() {
    for (const [type, listener] of Object.entries(this.splitterListeners || {})) {
      this.splitter.removeEventListener(type, listener);
    }
    this.splitterListeners = null;
  },

  stopDragging(event) {
    if (!this.drag || (event && event.pointerId !== this.drag.pointerId)) return;
    const { pointerId, previousPreference } = this.drag;
    this.drag = null;
    this.el.classList.remove("is-resizing");
    if (this.splitter.hasPointerCapture(pointerId)) {
      this.splitter.releasePointerCapture(pointerId);
    }
    if (this.preferredWidth !== previousPreference) this.savePreferredWidth();
  },

  widthBounds() {
    const available = Math.max(0, Math.floor(
      this.el.getBoundingClientRect().width - this.splitter.getBoundingClientRect().width - MIN_CONTENT_WIDTH,
    ));
    return { min: Math.min(this.minWidth, available), max: available };
  },

  setUserWidth(width) {
    const { min, max } = this.widthBounds();
    this.preferredWidth = Math.min(max, Math.max(min, Math.round(width)));
    this.syncWidth();
  },

  readPreferredWidth() {
    if (!this.preferenceKey) return null;
    try {
      const width = Number(window.localStorage.getItem(this.preferenceKey));
      return Number.isSafeInteger(width) && width > 0 ? width : null;
    } catch {
      return null;
    }
  },

  savePreferredWidth() {
    if (!this.preferenceKey) return;
    try {
      if (this.preferredWidth === null) {
        window.localStorage.removeItem(this.preferenceKey);
      } else {
        window.localStorage.setItem(this.preferenceKey, String(this.preferredWidth));
      }
    } catch {
      // Resizing still works for the current page without access to browser storage.
    }
  },

  syncWidth() {
    if (!this.desktop.matches || !this.splitter || !this.el.querySelector(this.sidebar)) {
      this.stopDragging();
      this.el.style.removeProperty(this.widthProperty);
      return;
    }

    const { min, max } = this.widthBounds();
    const cssDefault = parseFloat(getComputedStyle(this.el).getPropertyValue(`--${this.pane}-tree-default-width`));
    const requested = this.preferredWidth ?? (Number.isFinite(cssDefault) ? cssDefault : this.defaultWidth);
    this.currentWidth = Math.min(max, Math.max(min, Math.round(requested)));
    this.el.style.setProperty(this.widthProperty, `${this.currentWidth}px`);
    this.splitter.setAttribute("aria-valuemin", `${min}`);
    this.splitter.setAttribute("aria-valuemax", `${max}`);
    this.splitter.setAttribute("aria-valuenow", `${this.currentWidth}`);
    this.splitter.setAttribute("aria-valuetext", `${this.currentWidth} pixels`);
  },
};

export default {
  ...splitPane,
  pane: "storage",
  sidebar: "#storage-folder-tree",
  minWidth: 224,
  defaultWidth: 320,
};

export const KnowledgeSplitPane = {
  ...splitPane,
  pane: "knowledge",
  sidebar: "#knowledge-sidebar",
  minWidth: 200,
  defaultWidth: 272,
  preferenceKey: "gao-knowledge:sidebar-width",
};
