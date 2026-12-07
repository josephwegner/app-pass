(() => {
  const format = new Intl.DateTimeFormat(undefined, {
    month: "short", day: "numeric", year: "numeric",
    hour: "numeric", minute: "2-digit", timeZoneName: "short"
  });

  document.querySelectorAll("time[data-local-time]").forEach((time) => {
    const date = new Date(time.dateTime);
    if (!Number.isNaN(date.getTime())) time.textContent = format.format(date);
  });

  const deadlines = [...document.querySelectorAll("[data-expires]")];
  if (deadlines.length) {
    const deadlineText = (seconds) => {
      if (seconds <= 0) return "Deadline passed · verification pending";
      const hours = Math.floor(seconds / 3600);
      const minutes = Math.floor((seconds % 3600) / 60);
      const remainder = seconds % 60;
      const parts = [];
      if (hours) parts.push(`${hours}h`);
      if (minutes || hours) parts.push(`${minutes}m`);
      if (!hours) parts.push(`${remainder}s`);
      return `Expires in ${parts.join(" ")}`;
    };
    const updateDeadlines = () => {
      deadlines.forEach((node) => {
        const seconds = Math.ceil((Date.parse(node.dataset.expires) - Date.now()) / 1000);
        if (!Number.isNaN(seconds)) node.textContent = deadlineText(seconds);
      });
    };
    updateDeadlines();
    window.setInterval(updateDeadlines, 1000);
  }

  if (/^#(?:extend|revoke)-grant-\d+$/.test(window.location.hash)) {
    const action = document.getElementById(window.location.hash.slice(1));
    if (action instanceof HTMLDetailsElement) {
      action.open = true;
      action.querySelector("summary").focus();
    }
  }

  const drawer = document.querySelector("[data-drawer]");
  if (drawer && typeof drawer.showModal === "function") {
    drawer.removeAttribute("open");
    drawer.showModal();
    drawer.querySelector("[data-drawer-title]").focus();
    drawer.addEventListener("cancel", (event) => {
      event.preventDefault();
      window.location.assign(drawer.dataset.return);
    });
  }

  const requestForm = document.querySelector("[data-request-form]");
  if (requestForm) {
    const permissions = [...requestForm.querySelectorAll("[data-permission]:not(:disabled)")];
    const duration = requestForm.querySelector("[data-request-duration]");
    const reason = requestForm.querySelector("[data-request-reason]");
    const reference = requestForm.querySelector("[data-request-reference]");
    const manageWarning = requestForm.querySelector("[data-manage-warning]");
    const render = () => {
      const selected = permissions.filter((permission) => permission.checked);
      const names = selected.map(({ value }) => value.charAt(0).toUpperCase() + value.slice(1));
      requestForm.querySelector("[data-summary-permissions]").textContent = names.join(", ") || "Choose permissions";
      requestForm.querySelector("[data-summary-duration]").textContent = duration.value
        ? `${duration.selectedOptions[0].textContent} after activation`
        : "Choose a duration";
      requestForm.querySelector("[data-summary-reason]").textContent = reason.value.trim() || "Add a reason";
      requestForm.querySelector("[data-summary-reference]").textContent = reference.value.trim() || "—";
      manageWarning.hidden = !selected.some((permission) => permission.value === "manage");
      if (permissions.length > 0) {
        permissions[0].setCustomValidity(selected.length ? "" : "Select at least one permission.");
      }
    };
    requestForm.addEventListener("input", render);
    render();
  }
})();
