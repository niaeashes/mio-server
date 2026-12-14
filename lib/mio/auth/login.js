// The passkey ceremony of the sign-in page (see lib/mio/auth.rb). Runs in
// the browser sheet the app opens (ASWebAuthenticationSession); hands the
// result back by going to the mio://auth?code=... URL the server returns.
// Talks to this server only (same origin; the page's CSP allows nothing else).
"use strict";

const appChallenge = new URLSearchParams(location.search).get("app_challenge");

function b64uToBuf(s) {
  s = s.replace(/-/g, "+").replace(/_/g, "/");
  while (s.length % 4) s += "=";
  const bin = atob(s);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return bytes.buffer;
}

function bufToB64u(buf) {
  if (!buf) return null;
  let s = "";
  for (const b of new Uint8Array(buf)) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function post(path, body) {
  const res = await fetch(path, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
    credentials: "omit",
  });
  const json = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(json.error || `The server returned an error (${res.status})`);
  return json;
}

function showError(message) {
  const el = document.getElementById("error");
  el.textContent = message;
  el.hidden = !message;
}

function credentialJSON(cred) {
  const r = cred.response;
  const response = { clientDataJSON: bufToB64u(r.clientDataJSON) };
  if (r.attestationObject) {
    response.attestationObject = bufToB64u(r.attestationObject);
    response.transports = r.getTransports ? r.getTransports() : [];
  } else {
    response.authenticatorData = bufToB64u(r.authenticatorData);
    response.signature = bufToB64u(r.signature);
    response.userHandle = bufToB64u(r.userHandle);
  }
  return {
    type: cred.type,
    id: cred.id,
    rawId: bufToB64u(cred.rawId),
    authenticatorAttachment: cred.authenticatorAttachment || null,
    clientExtensionResults: cred.getClientExtensionResults ? cred.getClientExtensionResults() : {},
    response,
  };
}

// A cancelled passkey sheet is not an error worth shouting about.
function describe(e) {
  if (e && e.name === "NotAllowedError") return "The passkey request was cancelled or timed out.";
  if (e && e.name === "InvalidStateError") return "This passkey is already registered. Please sign in.";
  return (e && e.message) || "Something went wrong.";
}

async function run(button, work) {
  showError("");
  const buttons = document.querySelectorAll("button");
  buttons.forEach((b) => (b.disabled = true));
  try {
    const redirect = await work();
    if (typeof redirect !== "string" || !redirect.startsWith("mio://auth?")) throw new Error("The server's response could not be read.");
    location.href = redirect;
  } catch (e) {
    showError(describe(e));
    buttons.forEach((b) => (b.disabled = false));
  }
}

async function signIn() {
  const o = await post("/auth/login/options", { app_challenge: appChallenge });
  const pk = o.publicKey;
  pk.challenge = b64uToBuf(pk.challenge);
  (pk.allowCredentials || []).forEach((c) => (c.id = b64uToBuf(c.id)));
  const cred = await navigator.credentials.get({ publicKey: pk });
  const r = await post("/auth/login/verify", { ceremony: o.ceremony, credential: credentialJSON(cred) });
  return r.redirect;
}

async function register(invite, name) {
  const o = await post("/auth/register/options", { app_challenge: appChallenge, invite, name });
  const pk = o.publicKey;
  pk.challenge = b64uToBuf(pk.challenge);
  pk.user.id = b64uToBuf(pk.user.id);
  (pk.excludeCredentials || []).forEach((c) => (c.id = b64uToBuf(c.id)));
  const cred = await navigator.credentials.create({ publicKey: pk });
  const r = await post("/auth/register/verify", { ceremony: o.ceremony, credential: credentialJSON(cred) });
  return r.redirect;
}

document.addEventListener("DOMContentLoaded", () => {
  if (!appChallenge || !window.PublicKeyCredential) {
    document.getElementById("no-app").hidden = false;
    if (!window.PublicKeyCredential) document.getElementById("no-app").textContent = "Passkeys are not available in this browser.";
    document.getElementById("signin").hidden = true;
    document.getElementById("register").hidden = true;
    return;
  }
  const signinButton = document.getElementById("signin-button");
  signinButton.addEventListener("click", () => run(signinButton, signIn));
  document.getElementById("register-form").addEventListener("submit", (ev) => {
    ev.preventDefault();
    const invite = document.getElementById("invite").value;
    const name = document.getElementById("name").value;
    run(ev.submitter, () => register(invite, name));
  });
});
