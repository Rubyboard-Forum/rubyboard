// Only enhance rendered messages. Source, quotes and the visual editor keep
// their original links, including when a post is edited and saved again.
(() => {
  function videoId(raw) {
    if (!raw || /[\s\\]/.test(raw)) return;
    const match = raw.match(/^https:\/\/(youtu\.be|(?:www\.|m\.)?youtube\.com)(\/[^?#]*)(?:[?#].*)?$/i);
    if (!match) return;
    const [, host, path] = match;
    if (host.toLowerCase() === "youtu.be") {
      return path.match(/^\/([a-zA-Z0-9_-]{11})\/?$/)?.[1];
    }
    if (path === "/watch") {
      const values = new URL(raw).searchParams.getAll("v");
      if (values.length === 1 && /^[a-zA-Z0-9_-]{11}$/.test(values[0])) return values[0];
    }
    return path.match(/^\/(?:shorts|embed|live)\/([a-zA-Z0-9_-]{11})\/?$/)?.[1];
  }

  function boundary(node, before) {
    if (!node || /^(BR|PRE|BLOCKQUOTE|H[345]|UL|OL|DETAILS)$/.test(node.nodeName)) return true;
    if (node.nodeType !== Node.TEXT_NODE) return false;
    const text = node.textContent;
    if (before ? /\n[ \t]*$/.test(text) : /^[ \t]*\n/.test(text)) return true;
    return /^[ \t]*$/.test(text) && boundary(before ? node.previousSibling : node.nextSibling, before);
  }

  function enhance(body) {
    if (body.classList.contains("no-auto-links")) return;
    for (const link of body.querySelectorAll(":scope > a[href]")) {
      const address = link.getAttribute("href");
      const id = videoId(address);
      if (!id || link.textContent.trim() !== address ||
          !boundary(link.previousSibling, true) || !boundary(link.nextSibling, false)) continue;

      const box = document.createElement("span");
      box.className = "video-link";
      const button = document.createElement("button");
      button.type = "button";
      button.className = "button secondary";
      button.textContent = "Load YouTube video";
      button.setAttribute("aria-expanded", "false");
      const controls = document.createElement("span");
      const notice = document.createElement("small");
      notice.textContent = "Loading connects to YouTube and shares your IP address and this site’s origin.";
      link.replaceWith(box);
      link.textContent = "Open on YouTube";
      controls.append(button, link);
      box.append(controls, notice);

      let player;
      button.addEventListener("click", () => {
        if (player) {
          player.remove();
          player = null;
          button.textContent = "Load YouTube video";
          button.setAttribute("aria-expanded", "false");
          return;
        }
        player = document.createElement("iframe");
        player.title = "YouTube video";
        player.referrerPolicy = "strict-origin";
        player.setAttribute("sandbox", "allow-scripts allow-same-origin allow-presentation");
        player.allow = "encrypted-media; picture-in-picture; fullscreen";
        // Never forward the supplied host, tracking parameters or fragment.
        player.src = "https://www.youtube-nocookie.com/embed/" + id;
        box.append(player);
        button.textContent = "Close player";
        button.setAttribute("aria-expanded", "true");
      });
    }
  }

  document.querySelectorAll(".body").forEach(enhance);
  const preview = document.querySelector("#preview .body");
  if (preview) {
    new MutationObserver(changes => {
      if (changes.some(change => [...change.addedNodes].some(node => node.nodeName === "A"))) enhance(preview);
    }).observe(preview, { childList: true });
  }
})();
