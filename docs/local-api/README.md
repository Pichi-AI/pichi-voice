# Pichi Voice Local API guide

The guide for apps that start a Pichi Voice recording on the same iPhone or iPad and read its live transcript. It is in Russian and works for any caller.

| File | What it is |
|---|---|
| `index.html` | The interactive guide: every link and request, samples in Swift, React Native and cURL built from your own values, a sandbox that plays the whole exchange, search, and a print layout. |
| `openapi.yaml` | The HTTP part as OpenAPI 3.1. The page carries the same text and offers it for download. |

Open `index.html` in a browser; it is one file and can be sent to an integrator as it is. It loads its two fonts from Google Fonts and falls back to system fonts offline. The sandbox is a simulation: the real server refuses requests from web pages.

## PDF

The button «Сохранить в PDF» opens the browser's print dialog. To write a file directly, with the installed Google Chrome:

```bash
python3 scripts/dev/local-api-docs.py --pdf pichi-voice-local-api.pdf
```

The PDF is not kept in the repository.

## When the API changes

The contract is in [Pichi Local API on iPhone and iPad](../development/local-api-ios.md). Change the code, that page, `openapi.yaml` and `index.html` together, then copy the OpenAPI text into the page:

```bash
python3 scripts/dev/local-api-docs.py
```

`Tests/test_local_api_docs.py`, part of `scripts/dev/check.sh`, fails when a parameter, an error reason, a JSON key, a port or a limit differs between the code and the guide.
