(function () {
  "use strict";

  const SAMPLES = {
    refund:
      "I returned my item last week and still haven't received my refund. Can you check the status of my money back?",
    cancel:
      "I need assistance canceling my recent order because I no longer want this purchase.",
    payment:
      "My credit card keeps getting declined at checkout even though the billing details are correct. What payment methods do you accept?"
  };

  const STORAGE_KEYS = {
    idToken: "ml_cap_id_token",
    email: "ml_cap_email",
    verifier: "ml_cap_pkce_verifier",
    state: "ml_cap_oauth_state"
  };

  const config = window.APP_CONFIG || null;
  const authStatusEl = document.getElementById("auth-status");
  const signInBtn = document.getElementById("sign-in-btn");
  const signOutBtn = document.getElementById("sign-out-btn");
  const configBanner = document.getElementById("config-banner");
  const suspendedBanner = document.getElementById("suspended-banner");
  const errorBanner = document.getElementById("error-banner");
  const formEl = document.getElementById("predict-form");
  const inputEl = document.getElementById("ticket-input");
  const charCountEl = document.getElementById("char-count");
  const submitBtn = document.getElementById("submit-btn");
  const resultCard = document.getElementById("result-card");
  const categoryBadge = document.getElementById("category-badge");
  const intentBadge = document.getElementById("intent-badge");
  const confidenceValue = document.getElementById("confidence-value");
  const confidenceBar = document.getElementById("confidence-bar");
  const intentValue = document.getElementById("intent-value");
  const categoryValue = document.getElementById("category-value");
  const latencyValue = document.getElementById("latency-value");
  const requestIdValue = document.getElementById("request-id-value");
  const topPredictionsList = document.getElementById("top-predictions-list");
  const rawJsonOutput = document.getElementById("raw-json-output");

  function showError(message) {
    if (!message) {
      errorBanner.hidden = true;
      errorBanner.textContent = "";
      return;
    }
    errorBanner.textContent = message;
    errorBanner.hidden = false;
  }

  function toBase64Url(bytes) {
    let binary = "";
    for (let i = 0; i < bytes.length; i += 1) {
      binary += String.fromCharCode(bytes[i]);
    }
    return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }

  function randomBase64Url(byteLength) {
    const bytes = new Uint8Array(byteLength);
    window.crypto.getRandomValues(bytes);
    return toBase64Url(bytes);
  }

  async function pkceChallenge(verifier) {
    const encoded = new TextEncoder().encode(verifier);
    const digest = await window.crypto.subtle.digest("SHA-256", encoded);
    return toBase64Url(new Uint8Array(digest));
  }

  function decodeJwtPayload(token) {
    try {
      const parts = token.split(".");
      if (parts.length !== 3) {
        return null;
      }
      const padded = parts[1].replace(/-/g, "+").replace(/_/g, "/");
      const json = atob(padded.padEnd(padded.length + ((4 - (padded.length % 4)) % 4), "="));
      return JSON.parse(json);
    } catch (_err) {
      return null;
    }
  }

  function getValidIdToken() {
    const token = sessionStorage.getItem(STORAGE_KEYS.idToken);
    if (!token) {
      return null;
    }
    const claims = decodeJwtPayload(token);
    if (!claims || typeof claims.exp !== "number") {
      clearAuthSession();
      return null;
    }
    if (Date.now() >= (claims.exp - 30) * 1000) {
      clearAuthSession();
      return null;
    }
    return token;
  }

  function clearAuthSession() {
    sessionStorage.removeItem(STORAGE_KEYS.idToken);
    sessionStorage.removeItem(STORAGE_KEYS.email);
  }

  function renderAuthState() {
    const token = getValidIdToken();
    const email = sessionStorage.getItem(STORAGE_KEYS.email);
    if (token) {
      authStatusEl.textContent = email ? `Signed in: ${email}` : "Signed in";
      signInBtn.hidden = true;
      signOutBtn.hidden = false;
    } else {
      authStatusEl.textContent = "Signed out";
      signInBtn.hidden = false;
      signOutBtn.hidden = true;
    }
  }

  async function startLogin() {
    if (!config || !config.cognitoDomainUrl || !config.cognitoClientId) {
      configBanner.hidden = false;
      return;
    }
    const verifier = randomBase64Url(32);
    const state = randomBase64Url(16);
    const challenge = await pkceChallenge(verifier);
    sessionStorage.setItem(STORAGE_KEYS.verifier, verifier);
    sessionStorage.setItem(STORAGE_KEYS.state, state);

    const params = new URLSearchParams({
      response_type: "code",
      client_id: config.cognitoClientId,
      redirect_uri: config.redirectUri,
      scope: "openid email profile",
      state: state,
      code_challenge_method: "S256",
      code_challenge: challenge
    });
    window.location.assign(`${config.cognitoDomainUrl}/oauth2/authorize?${params.toString()}`);
  }

  function logout() {
    clearAuthSession();
    renderAuthState();
    if (config && config.cognitoDomainUrl && config.cognitoClientId) {
      const params = new URLSearchParams({
        client_id: config.cognitoClientId,
        logout_uri: config.redirectUri
      });
      window.location.assign(`${config.cognitoDomainUrl}/logout?${params.toString()}`);
    }
  }

  async function handleOAuthCallback() {
    const url = new URL(window.location.href);
    const code = url.searchParams.get("code");
    const returnedState = url.searchParams.get("state");
    const oauthError = url.searchParams.get("error_description") || url.searchParams.get("error");

    if (oauthError) {
      showError(`Sign-in error: ${oauthError}`);
      window.history.replaceState({}, document.title, url.pathname);
      return;
    }

    if (!code) {
      return;
    }

    const expectedState = sessionStorage.getItem(STORAGE_KEYS.state);
    const verifier = sessionStorage.getItem(STORAGE_KEYS.verifier);
    sessionStorage.removeItem(STORAGE_KEYS.state);
    sessionStorage.removeItem(STORAGE_KEYS.verifier);
    window.history.replaceState({}, document.title, url.pathname);

    if (!expectedState || !verifier || returnedState !== expectedState) {
      showError("Invalid OAuth state. Please try signing in again.");
      return;
    }

    const body = new URLSearchParams({
      grant_type: "authorization_code",
      client_id: config.cognitoClientId,
      code: code,
      redirect_uri: config.redirectUri,
      code_verifier: verifier
    });

    const resp = await fetch(`${config.cognitoDomainUrl}/oauth2/token`, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: body.toString()
    });
    const data = await resp.json();
    if (!resp.ok || !data.id_token) {
      showError("Could not exchange authorization code for ID token.");
      return;
    }

    // Store Cognito ID token specifically (API Gateway HTTP API JWT authorizer checks `aud`)
    sessionStorage.setItem(STORAGE_KEYS.idToken, data.id_token);
    const claims = decodeJwtPayload(data.id_token);
    if (claims && claims.email) {
      sessionStorage.setItem(STORAGE_KEYS.email, claims.email);
    }
    showError("");
    renderAuthState();
  }

  function formatPct(prob) {
    return `${Math.max(0, Math.min(100, Math.round((Number(prob) || 0) * 1000) / 10))}%`;
  }

  function renderTopPredictions(items) {
    topPredictionsList.textContent = "";
    const list = Array.isArray(items) ? items : [];
    list.forEach((item) => {
      const li = document.createElement("li");
      li.className = "top-k-item";

      const labelSpan = document.createElement("span");
      labelSpan.textContent = `${item.category || "OTHER"} / ${item.intent || "unknown"}`;

      const scoreStrong = document.createElement("strong");
      scoreStrong.textContent = formatPct(item.confidence);

      li.appendChild(labelSpan);
      li.appendChild(scoreStrong);
      topPredictionsList.appendChild(li);
    });
  }

  function renderPrediction(data) {
    const pct = Math.max(0, Math.min(100, Math.round((Number(data.confidence) || 0) * 1000) / 10));

    categoryBadge.textContent = data.category || "OTHER";
    intentBadge.textContent = data.intent || "unknown";
    confidenceValue.textContent = `${pct}%`;
    confidenceBar.style.width = `${pct}%`;
    intentValue.textContent = data.intent || "--";
    categoryValue.textContent = data.category || "--";
    latencyValue.textContent = `${data.latency_ms ?? "--"} ms`;
    requestIdValue.textContent = data.request_id || "--";
    renderTopPredictions(data.top_predictions);
    rawJsonOutput.textContent = JSON.stringify(data, null, 2);
    resultCard.hidden = false;
  }

  async function submitPrediction(event) {
    event.preventDefault();
    showError("");
    suspendedBanner.hidden = true;

    if (!config || !config.apiBaseUrl) {
      configBanner.hidden = false;
      return;
    }

    const idToken = getValidIdToken();
    if (!idToken) {
      showError("Please sign in first to obtain a Cognito ID token.");
      renderAuthState();
      return;
    }

    const text = inputEl.value.trim();
    if (!text) {
      showError("Please enter a support message before submitting.");
      return;
    }

    submitBtn.disabled = true;
    submitBtn.textContent = "Classifying (warming serverless model if idle)...";

    try {
      const resp = await fetch(`${config.apiBaseUrl}/predict`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Authorization": `Bearer ${idToken}`
        },
        body: JSON.stringify({ text })
      });

      let data = {};
      try {
        data = await resp.json();
      } catch (_parseErr) {
        data = {};
      }

      if (resp.status === 401) {
        clearAuthSession();
        renderAuthState();
        showError("Session expired or unauthorized (401). Please sign in again.");
        return;
      }

      if (resp.status === 503) {
        resultCard.hidden = true;
        suspendedBanner.hidden = false;
        return;
      }

      if (!resp.ok) {
        showError(data.error || `Prediction request failed (${resp.status}).`);
        return;
      }

      renderPrediction(data);
    } catch (_networkErr) {
      showError("Network error reaching API Gateway. Verify deployment and connectivity.");
    } finally {
      submitBtn.disabled = false;
      submitBtn.textContent = "Classify Ticket";
    }
  }

  function updateCharCount() {
    charCountEl.textContent = `${inputEl.value.length} / 2000`;
  }

  async function init() {
    if (!config || !config.apiBaseUrl || !config.cognitoDomainUrl || !config.cognitoClientId) {
      configBanner.hidden = false;
    }

    signInBtn.addEventListener("click", startLogin);
    signOutBtn.addEventListener("click", logout);
    inputEl.addEventListener("input", updateCharCount);
    formEl.addEventListener("submit", submitPrediction);

    document.querySelectorAll("[data-sample]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const key = btn.getAttribute("data-sample");
        if (SAMPLES[key]) {
          inputEl.value = SAMPLES[key];
          updateCharCount();
        }
      });
    });

    updateCharCount();
    await handleOAuthCallback();
    renderAuthState();
  }

  init();
})();
