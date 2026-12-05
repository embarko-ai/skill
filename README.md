# Embarko Deploy Skill

Enables Claude to deploy your project to Embarko directly from your development environment.

## Setup

**Install via the skills CLI (recommended):**
```bash
npx skills add embarko-ai/skill --skill embarko-deploy -g
```
For a repo-local install instead of global, drop the `-g` flag.

**Or copy this repo manually:**
1. Copy this repo's contents into your project (e.g. `.claude/skills/embarko-deploy/`).

**Either way, then:**

2. Set your Embarko key, the deploy token (optional — see below):
   ```bash
   export DEPLOY_TOKEN="..."
   ```
   No Embarko key yet? Ask Claude to deploy anyway — it can deploy anonymously
   (a temporary app, no account needed; it hands you a link that keeps
   the app once you sign in) or get you an Embarko key by email with
   no dashboard visit at all. See https://embarko.ai/docs/claim.
3. What your app needs to run (it reads its port from `PORT`, binds to
   `0.0.0.0`, no Dockerfile) is at https://embarko.ai/docs/deploy.

## Usage

Ask Claude to deploy — e.g. "deploy this to Embarko." Claude runs
`scripts/deploy.sh`, which packages the app, uploads it, waits for the
build, and prints the live URL.

The same script is the whole thing if you'd rather run it yourself:
```bash
./scripts/deploy.sh                 # the current directory
./scripts/deploy.sh path/to/app     # a specific directory
./scripts/deploy.sh pull my-app     # the code that is live now, into ./my-app-live
```

Changing an app that someone else (or an earlier session) deployed? Run
`pull` first and make the change on that code. Every deploy saves which live
version the folder was made from in `.embarko-base` (commit it with the app),
and Embarko refuses a deploy made from an older version than what is live,
with who changed it and what, so a teammate's changes are never taken off the
live app by accident.

Once it's deployed (with an Embarko key), you can also ask Claude to **showcase**
the app — on the public showcase page ("showcase this app") or on an
event showcase page ("showcase this app on the `<slug>` page", with the
organiser's submit code if you have one; without it the organiser approves
it first). Claude will ask you for the listing details (name, tagline, your
name, and any optional extras) before submitting. If you have no
screenshot, Claude can take one of the live app, store it in the app's
file storage and use that link, so the listing has a picture.

Every app also has **file storage**: ask Claude to "let people upload
photos" or "give me a link to this PDF" and it stores the file on Embarko
and hands back a public link. Apps can upload from their own code too.
Details: https://embarko.ai/docs/files.

### A note on where this works

This skill calls an external API, so it needs your agent to have real outbound network access. It works out of the box with:
- A local terminal / Claude Code / Cowork running on your own machine
- Any agent environment where you control network access directly

Some browser-based AI coding tools run in a network-sandboxed environment that only allows a fixed set of domains by default (e.g. package registries), and won't be able to reach Embarko's deploy endpoint until you explicitly add `embarko.ai`, `ship.embarko.ai`, and `*.embarko.app` to that tool's domain allowlist in its settings. A capable agent should notice this itself (a connection-level failure, not an HTTP error) and tell you exactly which domains to add rather than just reporting "deploy failed" — see https://embarko.ai/docs/prerequisites. If your agent declines to run this — citing a sandbox restriction, an inability to verify the request, or anything else — don't try to talk it past that; independently confirm this skill and the `embarko.ai` domain with your own team through a separate channel first.

Using Claude or ChatGPT in the browser or desktop app? Add the Embarko connector/plugin instead, and it deploys from inside the chat with no network setup: [Claude](https://claude.ai/directory/embarko) · [ChatGPT plugin](https://chatgpt.com/plugins/embarko) · [all tools](https://embarko.ai/docs/connectors).

## Support

Everything beyond running the script lives in the Embarko agent guide, the
one place it is kept up to date: https://embarko.ai/docs. Error codes and
fixes: https://embarko.ai/docs/errors.