const $ = (id) => document.getElementById(id);
const ask = (msg) => chrome.runtime.sendMessage(msg);

function showError(message) {
  $("error").textContent = message;
  $("error").hidden = !message;
}

function render(s) {
  const dot = document.querySelector(".dot");
  const connected = !!s.linked;

  dot.className = "dot " + (!connected ? "off" : s.paused ? "paused" : "on");
  $("label").textContent = !connected ? "not connected" : s.paused ? "paused" : `linked to port ${s.port}`;
  $("detail").textContent = connected
    ? `${s.browser} ${s.version}${s.tabId ? " · driving 1 tab" : " · idle"}`
    : "start Agent Garrett, then press Connect";
  $("pause").textContent = s.paused ? "Resume" : "Pause";
  if (connected) $("port").value = s.port;
  $("port").disabled = connected;
  $("connect").disabled = connected;
  $("pause").disabled = !connected;
  $("disconnect").disabled = s.disconnected;
}

async function refresh(action) {
  showError("");
  const port = $("port");
  if (action === "connect" && !port.validity.valid) {
    showError("Enter a whole port number from 1 to 65535, or leave it blank.");
    port.focus();
    return;
  }
  for (const id of ["port", "connect", "pause", "disconnect"]) $(id).disabled = true;
  try {
    if (action) {
      const msg = { type: action };
      if (action === "connect") {
        $("label").textContent = "connecting…";
        msg.port = port.value ? port.valueAsNumber : 0;
      }
      if (action === "pause") msg.paused = !(await ask({ type: "status" })).paused;
      const result = await ask(msg);
      if (!result.ok) showError(action === "connect"
        ? "Agent Garrett did not answer. Check the port and that the app is running."
        : "The link could not be updated. Try again.");
    }
    const state = await ask({ type: "status" });
    if (state.ok === false) throw new Error();
    render(state);
  } catch (_) {
    $("label").textContent = "status unavailable";
    $("detail").textContent = "";
    document.querySelector(".dot").className = "dot off";
    showError("Reopen the browser link to check its status.");
  }
}

for (const action of ["connect", "pause", "disconnect"]) $(action).onclick = () => refresh(action);
refresh();
