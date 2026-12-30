document.querySelectorAll(".pinboard-filter").forEach(filter => {
  const box = filter.querySelector("input");
  const count = filter.querySelector("output");
  const rows = Array.from(filter.nextElementSibling.querySelectorAll("li"));
  const titles = rows.map(row => row.querySelector("a").textContent.toLocaleLowerCase());

  function update() {
    const query = box.value.trim().toLocaleLowerCase();
    let matches = 0;
    rows.forEach((row, i) => {
      row.hidden = !titles[i].includes(query);
      if (!row.hidden) matches++;
    });
    count.textContent = query ? matches + " / " + rows.length : "";
  }

  box.addEventListener("input", update);
  filter.hidden = false;
  update();
});
