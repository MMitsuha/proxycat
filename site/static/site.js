// Without JavaScript each gallery card opens its full-resolution PNG.
const viewer = document.getElementById("viewer");
if (viewer && typeof viewer.showModal === "function") {
  const fullImage = viewer.querySelector("img");
  const title = document.getElementById("viewer-title");
  document.querySelectorAll("[data-shot]").forEach(card => {
    card.addEventListener("click", event => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      title.textContent = card.querySelector("strong").textContent;
      fullImage.alt = card.querySelector("img").alt;
      fullImage.src = card.href;
      viewer.showModal();
    });
  });
  viewer.addEventListener("click", event => {
    if (event.target !== viewer) return;
    const rect = viewer.getBoundingClientRect();
    if (event.clientX < rect.left || event.clientX > rect.right ||
        event.clientY < rect.top || event.clientY > rect.bottom) viewer.close();
  });
}
