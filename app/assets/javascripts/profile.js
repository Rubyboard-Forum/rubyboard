(() => {
  const form = document.querySelector("#profile-settings");
  if (!form) return;

  const signature = form.elements["member[signature]"];
  const preview = form.querySelector(".signature-preview");
  const reminder = form.querySelector(".unsaved-profile");
  const snapshot = () => new URLSearchParams(new FormData(form)).toString();
  const original = snapshot();
  const failed = form.dataset.invalid === "true";

  function warnIfChanged(event) {
    event.preventDefault();
    event.returnValue = true;
  }

  function update() {
    preview.hidden = signature.value.trim() === "" || signature.value === signature.defaultValue;
    if (!preview.hidden) preview.querySelector("p").textContent = signature.value;
    const editing = failed || snapshot() !== original;
    reminder.hidden = !editing;
    if (editing) window.addEventListener("beforeunload", warnIfChanged);
    else window.removeEventListener("beforeunload", warnIfChanged);
  }

  form.addEventListener("input", update);
  form.addEventListener("change", update);
  form.addEventListener("submit", () => window.removeEventListener("beforeunload", warnIfChanged));
  window.addEventListener("pageshow", update);
  update();
})();
