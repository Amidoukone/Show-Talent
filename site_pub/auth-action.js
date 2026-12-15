(function () {
  "use strict";

  var path = (window.location.pathname || "").toLowerCase();
  var isReset = path.indexOf("/reset") === 0 || path.indexOf("/account/reset") === 0;
  var action = isReset ? "reset" : "verify";
  var appName = "Adfoot";

  var copy = {
    reset: {
      initialTitle: "Créer votre mot de passe",
      initialDescription:
        "Saisissez un mot de passe pour activer votre compte.",
      processing: "Vérification du lien...",
      successTitle: "Mot de passe créé",
      successDescription:
        "Vous pouvez maintenant vous connecter à Adfoot.",
      invalidLink:
        "Ce lien est invalide ou expiré. Demandez un nouveau lien à l'administration.",
      missingTitle: "Aucun lien à traiter",
      missingCode:
        "Cette page a été ouverte sans lien d'action. Si vous venez de " +
        "définir votre mot de passe, il est bien enregistré : ouvrez " +
        "l'application Adfoot et connectez-vous. Sinon, ouvrez le lien " +
        "complet reçu par e-mail, ou demandez-en un nouveau à " +
        "l'administration.",
    },
    verify: {
      initialTitle: "Vérification e-mail",
      initialDescription:
        "Validation de votre adresse e-mail en cours.",
      processing: "Vérification du lien...",
      successTitle: "E-mail vérifié",
      successDescription:
        "Ouvrez le lien de création du mot de passe.",
      invalidLink:
        "Ce lien est invalide ou expiré. Demandez un nouveau lien à l'administration.",
      missingTitle: "Aucun lien à traiter",
      missingCode:
        "Cette page a été ouverte sans lien d'action. Si vous venez de " +
        "valider votre adresse, c'est fait : ouvrez le lien de création du " +
        "mot de passe reçu par e-mail. Sinon, ouvrez le lien complet reçu " +
        "par e-mail, ou demandez-en un nouveau à l'administration.",
    },
  }[action];

  var titleNode = document.getElementById("action-title");
  var descriptionNode = document.getElementById("action-description");
  var hintNode = document.getElementById("action-hint");
  var metaNode = document.getElementById("action-meta");
  var statusNode = document.getElementById("action-status");
  var successPanelNode = document.getElementById("success-panel");
  var resetForm = document.getElementById("reset-form");
  var passwordNode = document.getElementById("new-password");
  var confirmNode = document.getElementById("confirm-password");
  var submitNode = document.getElementById("submit-password");

  function setText(node, text) {
    if (node) node.textContent = text;
  }

  function setState(kind, title, description, status) {
    setText(titleNode, title);
    setText(descriptionNode, description);
    setText(statusNode, status || "");
    if (statusNode) {
      statusNode.className = "status " + (kind || "info");
      statusNode.hidden = !status;
    }
    if (successPanelNode && kind !== "success") {
      successPanelNode.hidden = true;
    }
  }

  function setBusy(isBusy) {
    if (passwordNode) passwordNode.disabled = isBusy;
    if (confirmNode) confirmNode.disabled = isBusy;
    if (submitNode) {
      submitNode.disabled = isBusy;
      submitNode.textContent = isBusy ?
        "Traitement en cours..." :
        "Définir le mot de passe";
    }
  }

  function parseParamsFromUrl(rawUrl, depth) {
    var out = {};
    if (!rawUrl || depth > 3) return out;

    try {
      var parsed = new URL(rawUrl, window.location.origin);
      parsed.searchParams.forEach(function (value, key) {
        if (!out[key]) out[key] = value;
      });

      if (parsed.hash && parsed.hash.length > 1) {
        new URLSearchParams(parsed.hash.slice(1)).forEach(function (value, key) {
          if (!out[key]) out[key] = value;
        });
      }

      ["link", "continueUrl", "deep_link_id"].forEach(function (key) {
        if (out[key]) {
          var nested = parseParamsFromUrl(out[key], depth + 1);
          Object.keys(nested).forEach(function (nestedKey) {
            if (!out[nestedKey]) out[nestedKey] = nested[nestedKey];
          });
        }
      });
    } catch (_) {}

    return out;
  }

  // Mobile action links can carry a native app key. Browser calls must use
  // the web key configured for this hostname and the same Firebase project.
  function webKeyForAction(linkKey) {
    var domains = window.__ADFOOT_AUTH_DOMAINS__;
    var config = domains && domains[window.location.hostname];
    if (!linkKey || !config || !config.apiKey) return "";
    if (config.apiKey === linkKey ||
        (Array.isArray(config.mobileApiKeys) && config.mobileApiKeys.includes(linkKey))) {
      return config.apiKey;
    }
    return "";
  }

  function firebaseRequest(methodName, payload, apiKey) {
    var controller = new AbortController();
    var timeout = setTimeout(function () { controller.abort(); }, 15000);
    return fetch(
      "https://identitytoolkit.googleapis.com/v1/" +
        methodName +
        "?key=" +
        encodeURIComponent(apiKey),
      {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify(payload),
        signal: controller.signal,
      }
    ).then(function (response) {
      return response.json().then(function (body) {
        if (!response.ok || body.error) {
          var code =
            body && body.error && body.error.message ?
              body.error.message :
              "REQUEST_FAILED";
          var error = new Error(code);
          error.code = code;
          throw error;
        }
        return body;
      });
    }).finally(function () { clearTimeout(timeout); });
  }

  function userMessage(error) {
    if (error && error.name === "AbortError") {
      return "Le serveur met trop de temps à répondre. Vérifiez votre connexion puis réessayez.";
    }
    var code = (error && error.code ? error.code : "").toString();
    if (code.indexOf("EXPIRED_OOB_CODE") >= 0) {
      return "Ce lien a expiré. Demandez un nouveau lien à l'administration.";
    }
    if (code.indexOf("INVALID_OOB_CODE") >= 0) {
      return "Ce lien est invalide ou a déjà été utilisé.";
    }
    if (code.indexOf("WEAK_PASSWORD") >= 0) {
      return "Le mot de passe est trop faible. Utilisez au moins 6 caractères.";
    }
    if (code.indexOf("API_KEY_INVALID") >= 0) {
      return "Ce lien ne permet pas de traiter votre demande. Contactez l’équipe Adfoot.";
    }
    return "L'opération a échoué. Vérifiez le lien puis réessayez.";
  }

  function linkFailure(error) {
    var message = userMessage(error);
    // Reloading the sanitized URL cannot restart the action.
    var help = error && error.code && error.name !== "AbortError" ?
      "" : "Pour réessayer, rouvrez le lien reçu par e-mail.";
    setState("danger", copy.initialTitle, help, message);
  }

  function revealSuccess(title, description) {
    setState("success", title, description, "Opération terminée avec succès.");
    if (resetForm) resetForm.hidden = true;
    if (successPanelNode) successPanelNode.hidden = false;
    if (hintNode) hintNode.hidden = false;
  }

  function configureLinks() {
    if (hintNode) hintNode.hidden = true;
    if (metaNode) {
      metaNode.textContent = isReset ?
        "Création de votre mot de passe" : "Validation de votre adresse e-mail";
    }
  }

  /**
   * The page was opened with no oobCode at all.
   *
   * This is not the same thing as a bad link, and treating it as one was a
   * defect the user could see. `ActionCodeSettings.url` sends the mobile
   * flows here as their *continueUrl*, the page Firebase's own action
   * handler forwards to once the reset has already succeeded, and it
   * forwards without any code, because there is nothing left to apply. The
   * reward for changing your password in a browser was therefore a red
   * "Ce lien est invalide ou expiré. Demandez un nouveau lien à
   * l'administration."
   *
   * A genuinely expired or reused link is a different branch: it carries an
   * oobCode, reaches Firebase, and is refused there with its own message. So
   * nothing legitimate is softened by making this one calm, and it stays
   * honest about the other way of arriving here, a truncated link.
   */
  function showMissingCode() {
    setState("info", copy.missingTitle, copy.missingCode, "");
    if (resetForm) resetForm.hidden = true;
    if (hintNode) hintNode.hidden = true;
  }

  function initReset(params) {
    var resetReady = false;
    var resetBusy = false;
    var resetCompleted = false;
    var apiKey = webKeyForAction(params.apiKey);
    var oobCode = params.oobCode;
    if (!oobCode) {
      showMissingCode();
      return;
    }
    // An oobCode with no apiKey is a link that really was mangled, so this
    // stays the hard error it was.
    if (!apiKey) {
      setState("danger", copy.initialTitle, copy.invalidLink, copy.invalidLink);
      return;
    }

    setState("info", copy.initialTitle, copy.initialDescription, copy.processing);
    firebaseRequest("accounts:resetPassword", {oobCode: oobCode}, apiKey)
      .then(function (result) {
        var email = result.email || "";
        setState(
          "info",
          copy.initialTitle,
          email ?
            "Compte : " + email + ". Saisissez votre nouveau mot de passe." :
            copy.initialDescription,
          ""
        );
        resetReady = true;
        setBusy(false);
        if (resetForm) resetForm.hidden = false;
      })
      .catch(linkFailure);

    if (resetForm) {
      resetForm.addEventListener("submit", function (event) {
        event.preventDefault();
        if (!resetReady || resetBusy || resetCompleted) return;
        var password = passwordNode ? passwordNode.value : "";
        var confirmation = confirmNode ? confirmNode.value : "";

        if (password.length < 6) {
          setState(
            "danger",
            copy.initialTitle,
            copy.initialDescription,
            "Le mot de passe doit contenir au moins 6 caractères."
          );
          return;
        }
        if (password !== confirmation) {
          setState(
            "danger",
            copy.initialTitle,
            copy.initialDescription,
            "Les deux mots de passe ne correspondent pas."
          );
          return;
        }

        resetBusy = true;
        setBusy(true);
        setState("info", copy.initialTitle, copy.initialDescription, "Création du mot de passe...");
        firebaseRequest(
          "accounts:resetPassword",
          {oobCode: oobCode, newPassword: password},
          apiKey
        )
          .then(function () {
            resetCompleted = true;
            if (passwordNode) passwordNode.value = "";
            if (confirmNode) confirmNode.value = "";
            revealSuccess(copy.successTitle, copy.successDescription);
          })
          .catch(function (error) {
            if (/INVALID_OOB_CODE|EXPIRED_OOB_CODE/.test(error && error.code)) {
              resetReady = false;
              resetForm.hidden = true;
              if (passwordNode) passwordNode.value = "";
              if (confirmNode) confirmNode.value = "";
              linkFailure(error);
              return;
            }
            setState("danger", copy.initialTitle, copy.initialDescription, userMessage(error));
          })
          .finally(function () {
            resetBusy = false;
            if (resetReady && !resetCompleted) setBusy(false);
          });
      });
    }
  }

  function initVerify(params) {
    var apiKey = webKeyForAction(params.apiKey);
    var oobCode = params.oobCode;
    if (!oobCode) {
      showMissingCode();
      return;
    }
    if (!apiKey) {
      setState("danger", copy.initialTitle, copy.invalidLink, copy.invalidLink);
      return;
    }

    setState("info", copy.initialTitle, copy.initialDescription, copy.processing);
    firebaseRequest("accounts:update", {oobCode: oobCode}, apiKey)
      .then(function () {
        revealSuccess(copy.successTitle, copy.successDescription);
      })
      .catch(linkFailure);
  }

  configureLinks();
  var params = parseParamsFromUrl(window.location.href, 0);
  // Keep the action code in memory only, including links nested in fragments.
  if (params.oobCode && window.history && window.history.replaceState) {
    try {
      window.history.replaceState(null, "", window.location.pathname);
    } catch (_) {
      // Some embedded browsers disallow history updates.
    }
  }
  if (isReset) {
    initReset(params);
  } else {
    initVerify(params);
  }
})();
