(() => {
  const form = document.getElementById("pick-replies");
  if (!form) return;
  const count = form.querySelector("#selected-count");
  function update() {
    count.value = form.querySelectorAll('input[name="posts[]"]:is(:checked,[type="hidden"])').length;
    const split = form.querySelector("#operation_split").checked;
    form.querySelector(".split-title").hidden = !split;
    form.querySelector("#title").required = split;
  }
  form.addEventListener("change", update);
  form.addEventListener("keydown", event => {
    if (event.key !== "Enter" || event.isComposing || !event.target.matches("input[type=text],input[type=number]")) return;
    event.preventDefault();
    const jump = event.target.name === "jump_to";
    form.requestSubmit(form.querySelector(jump ? '[name="page_to"][value="jump"]' : "input[type=submit]"));
  });
  window.addEventListener("pageshow", update);
  update();
})();
