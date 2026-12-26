import KnowledgeFinder, { KnowledgeFolderDialog } from "./hooks/knowledge_finder";
import KnowledgeDraft, { clearSavedDraft } from "./hooks/knowledge_draft";
import KnowledgeYaml from "./hooks/knowledge_yaml";
import TerminalHook from "./hooks/terminal_hook";
import ClipboardHook from "./hooks/clipboard_hook";
import AccessibleDialog, { closeDialogAndFocus } from "./hooks/accessible_dialog";
import ProxyRulesSourceViewer from "./hooks/proxy_rules_source_viewer";
import StorageSplitPane, { KnowledgeSplitPane } from "./hooks/storage_split_pane";
import StorageFolderActions from "./hooks/storage_folder_actions";
import "./custom_elements/json_viewer";
import { ThemeSwitcher as UpstreamThemeSwitcher, PageHeader, Spotlight, DuskmoonPopover, DuskmoonLeftMenu } from "duskmoon_phoenix/hooks";

import { WebComponentHook, FormElementHook } from "duskmoon_phoenix/elements";

// Register duskmoon custom elements
import "@duskmoon-dev/elements/register";
import "@duskmoon-dev/el-markdown/register";
import "@duskmoon-dev/el-markdown-input/register";

window.addEventListener("phx:close-dialog", (event) => {
  closeDialogAndFocus(event.detail);
});

const darkQuery = window.matchMedia("(prefers-color-scheme: dark)");

function resolveTheme(theme) {
  return (!theme || theme === "default") ? (darkQuery.matches ? "moonlight" : "sunshine") : theme;
}

function applyTheme(theme) {
  document.documentElement.setAttribute("data-theme", resolveTheme(theme));
}

const ThemeSwitcher = {
  mounted() {
    UpstreamThemeSwitcher.mounted.call(this);

    applyTheme(this.el.dataset.theme || localStorage.getItem("theme") || "default");

    this._gsmlgMediaListener = () => {
      const theme = localStorage.getItem("theme") || "default";
      if (theme === "default") applyTheme(theme);
    };
    darkQuery.addEventListener("change", this._gsmlgMediaListener);

    this._gsmlgChangeListeners = [];
    this.el.querySelectorAll(".theme-controller-item").forEach(input => {
      const listener = (event) => requestAnimationFrame(() => applyTheme(event.target.value));
      input.addEventListener("change", listener);
      this._gsmlgChangeListeners.push({ element: input, listener });
    });
  },
  updated() {
    UpstreamThemeSwitcher.updated?.call(this);
    applyTheme(this.el.dataset.theme || localStorage.getItem("theme") || "default");
  },
  destroyed() {
    this._gsmlgChangeListeners?.forEach(({ element, listener }) => {
      element.removeEventListener("change", listener);
    });
    this._gsmlgChangeListeners = null;

    if (this._gsmlgMediaListener) {
      darkQuery.removeEventListener("change", this._gsmlgMediaListener);
      this._gsmlgMediaListener = null;
    }

    UpstreamThemeSwitcher.destroyed?.call(this);
  },
};

// LiveView delivers this after the form hook may already have been removed.
window.addEventListener("phx:knowledge-draft-saved", ({ detail }) => clearSavedDraft(window, detail.key, detail.snapshot));

export const hooks = {
  KnowledgeDraft,
  KnowledgeFinder,
  KnowledgeFolderDialog,
  KnowledgeYaml,
  Terminal: TerminalHook,
  Clipboard: ClipboardHook,
  AccessibleDialog,
  ProxyRulesSourceViewer,
  StorageSplitPane,
  KnowledgeSplitPane,
  StorageFolderActions,
  WebComponentHook,
  FormElementHook,
  ThemeSwitcher,
  PageHeader,
  Spotlight,
  DuskmoonPopover,
  DuskmoonLeftMenu,
};
