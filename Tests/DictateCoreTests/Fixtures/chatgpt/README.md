These are offline protocol fixtures based on the documented SIWC field and
event contracts read on 2026-10-12, with synthetic credential values and response text.
They are not recordings of an authenticated session. Live captures and timing
must wait for his first browser consent. The fixture ID token was signed locally
with a disposable RSA key; only its public key is retained.

Sources:

- https://developers.openai.com/siwc/token-sharing-open-source/sign-in
- https://developers.openai.com/siwc/token-sharing-open-source/token-reference
- https://developers.openai.com/siwc/token-sharing-open-source/profiles-and-sessions
- https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference
- https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations

The refresh fixture deliberately omits scope and ID token to exercise retention
of the existing grant and identity hint while both renewable credentials rotate.
