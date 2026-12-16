// All links and examples are rendered at build time, including in offline previews.
for (const block of document.querySelectorAll("main pre > code")) {
  const button = document.createElement("button");
  button.className = "copy-code";
  button.textContent = "Copy code";
  button.type = "button";
  button.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(block.textContent);
      button.textContent = "Copied!";
    } catch {
      const range = document.createRange();
      range.selectNodeContents(block);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      button.textContent = "Selected — copy now";
    }
    setTimeout(() => { button.textContent = "Copy code"; }, 2200);
  });
  block.parentElement.after(button);
}

const search = document.querySelector("#api-search");
if (search) {
  const list = document.querySelector("#api-results");
  const count = document.querySelector("#api-count");
  const entries = Array.from(list.children, item => [item, item.textContent.toLowerCase()]);
  search.parentElement.hidden = false;
  function filter() {
    const query = search.value.toLowerCase().trim().replace(/\(.*$/, "");
    let matches = 0;
    for (const [item, text] of entries) {
      const found = query && text.includes(query);
      if (found) matches++;
      item.hidden = !found || matches > 20;
    }
    list.hidden = !matches;
    count.textContent = !query ? "" : !matches ? "No matches. Try a shorter name or browse by area below."
      : matches > 20 ? `Showing 20 of ${matches} results. Type more to narrow the list.`
      : `${matches} result${matches === 1 ? "" : "s"}`;
  }
  search.addEventListener("input", filter);
  filter();
}
