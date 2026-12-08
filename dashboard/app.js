"use strict";

const $ = (selector) => document.querySelector(selector);
const fixture = $("#fixture");
let jobs = {};
let publishedRenders = false;

async function request(path, options) {
  const response = await fetch(path, options);
  if (!response.ok) {
    let message = response.statusText;
    try { message = (await response.json()).error || message; } catch {}
    throw new Error(message);
  }
  return response.json();
}

function result(element, text, state) {
  element.textContent = text;
  element.dataset.state = state;
}

function chooseFixture() {
  const key = fixture.value;
  $("#input-audio").src = `media/${key}-input.wav`;
  $("#reference-audio").src = `media/${key}-reference.wav`;
  const rendered = $("#rust-audio");
  rendered.hidden = !publishedRenders;
  $("#rust-empty").hidden = publishedRenders;
  if (publishedRenders) rendered.src = `rendered/${key}.wav`;
  else {
    rendered.removeAttribute("src");
    rendered.load();
  }
  $("#strike-result").textContent = "";
}

async function refresh() {
  const value = await request("api/status");
  jobs = value.jobs;
  $("#run-location").textContent = `Session files are saved in ${value.run}`;
  for (const [action, job] of Object.entries(jobs)) {
    const label = document.querySelector(`[data-status="${action}"]`);
    if (label) result(label, job.message, job.state);
    const button = document.querySelector(`[data-run="${action}"]`);
    if (button) button.disabled = job.state === "running";
  }
  $("#run-all").disabled = ["rust", "firmware", "live-repeat"].some(
    (action) => jobs[action]?.state === "running"
  );
  if (!publishedRenders && jobs.rust?.state === "done") {
    publishedRenders = true;
    chooseFixture();
  }
  if ($("#fresh").hidden && jobs.firmware?.state === "done") {
    $("#fresh").hidden = false;
    $("#fresh-audio").src = "rendered/fresh-fade.wav";
  }
}

async function run(action) {
  const label = document.querySelector(`[data-status="${action}"]`);
  try {
    await request(`api/run/${action}`, {method: "POST"});
    await refresh();
  } catch (error) {
    if (label) result(label, error.message, "error");
  }
}

for (const button of document.querySelectorAll("[data-run]")) {
  button.addEventListener("click", () => run(button.dataset.run));
}
$("#run-all").addEventListener("click", () => {
  for (const action of ["rust", "firmware", "live-repeat"]) run(action);
});

fixture.addEventListener("change", chooseFixture);
$("#strike").addEventListener("click", async () => {
  const button = $("#strike");
  const label = $("#strike-result");
  const selected = fixture.value;
  button.disabled = true;
  result(label, "Rendering from the selected input…", "running");
  try {
    const {path} = await request(`api/strike/${selected}`, {method: "POST"});
    if (fixture.value !== selected) return;
    const rendered = $("#rust-audio");
    rendered.src = path;
    rendered.hidden = false;
    $("#rust-empty").hidden = true;
    result(label, "Rendered in Rust.", "done");
    try { await rendered.play(); } catch {}
  } catch (error) {
    result(label, error.message, "error");
  } finally {
    button.disabled = false;
  }
});


$("#own-audio").addEventListener("change", async (event) => {
  const file = event.target.files[0];
  if (!file) return;
  const label = $("#strike-result");
  const strike = $("#strike");
  strike.disabled = true;
  event.target.disabled = true;
  result(label, "Rendering your WAV through A01…", "running");
  try {
    const {path} = await request("api/play-file", {method: "POST", body: file});
    const rendered = $("#rust-audio");
    rendered.src = path;
    rendered.hidden = false;
    $("#rust-empty").hidden = true;
    result(label, "Your WAV was rendered in Rust.", "done");
    try { await rendered.play(); } catch {}
  } catch (error) {
    result(label, error.message, "error");
  } finally {
    strike.disabled = false;
    event.target.disabled = false;
  }
});

$("#hardware").addEventListener("change", async (event) => {
  const file = event.target.files[0];
  if (!file) return;
  const label = $("#hardware-result");
  result(label, "Comparing PCM frames…", "running");
  try {
    const {message} = await request("api/compare", {method: "POST", body: file});
    result(label, message, message.includes("match") ? "done" : "error");
  } catch (error) {
    result(label, error.message, "error");
  }
});

for (const player of document.querySelectorAll("audio")) {
  player.addEventListener("play", () => {
    for (const other of document.querySelectorAll("audio")) {
      if (other !== player) other.pause();
    }
  });
}

refresh().catch(() => {});
setInterval(() => refresh().catch(() => {}), 750);
