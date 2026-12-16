async function highlight(details) {
  const code = details.querySelector("code.language-yaml");
  if (!details.open || !code || code.firstElementChild) return;

  const [{ yaml }, { classHighlighter, highlightTree }] = await Promise.all([
    import("@duskmoon-dev/code-engine/lang/yaml"),
    import("@duskmoon-dev/code-engine/parser/highlight"),
  ]);
  if (!details.open || !code.isConnected || code.firstElementChild) return;

  const source = code.textContent;
  const fragment = code.ownerDocument.createDocumentFragment();
  let offset = 0;
  highlightTree(yaml().language.parser.parse(source), classHighlighter, (from, to, classes) => {
    if (from > offset) fragment.append(source.slice(offset, from));
    const token = code.ownerDocument.createElement("span");
    token.className = classes;
    token.textContent = source.slice(from, to);
    fragment.append(token);
    offset = to;
  });
  if (offset < source.length) fragment.append(source.slice(offset));
  code.replaceChildren(fragment);
}

export default {
  mounted() {
    this.onToggle = () => highlight(this.el);
    this.el.addEventListener("toggle", this.onToggle);
    return this.onToggle();
  },

  updated() {
    return this.onToggle();
  },

  destroyed() {
    this.el.removeEventListener("toggle", this.onToggle);
  },
};
