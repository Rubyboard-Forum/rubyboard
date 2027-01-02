// The URL fragment is visible only to the browser. Pass the post number
// to the sign-in form if the reader arrived through a permanent link.
(() => {
  const links = [...document.querySelectorAll("a[data-return-to-topic]")];
  const signIn = links[0] && new URL(links[0].href);
  for (const link of document.querySelectorAll("header a[href]")) {
    if (signIn && link.pathname === signIn.pathname) {
      const reading = new URL(signIn);
      reading.searchParams.delete("back_reply");
      link.href = reading.href;
      links.push(link);
    }
  }
  function update() {
    const post = /^#post-([1-9]\d*)$/.exec(location.hash);
    for (const link of links) {
      const url = new URL(link.href);
      url.searchParams.delete("back_post");
      if (post && document.getElementById(post[0].slice(1))) url.searchParams.set("back_post", post[1]);
      link.href = url.href;
    }
  }
  update();
  window.addEventListener("hashchange", update);
})();
