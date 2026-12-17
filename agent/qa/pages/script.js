fetch("data.json").then(function (r) { return r.json(); }).then(function (d) {
  document.getElementById("ok").textContent = "data: " + d.items.length;
});
fetch("missing.json").then(function (r) {
  document.getElementById("missing").textContent = "missing: " + r.status;
});
