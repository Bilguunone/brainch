# Setting up a Brainch backend

## 1. Supabase project

Create a project in your **personal** Supabase organization, not a work one. Then:

```bash
supabase link --project-ref <ref>
supabase db push              # applies supabase/migrations
supabase functions deploy mcp --no-verify-jwt
```

`--no-verify-jwt` matters. The MCP function has to answer unauthenticated requests itself with a `401` that points at its OAuth metadata. PostgREST still verifies every token on every rpc.

Optional: set `BRAINCH_MCP_URL` as a function secret if you put the function behind a custom domain.

The in-app chat is a second function. It needs an Anthropic API key (a Console account at
platform.claude.com, billed separately from a Claude plan):

```bash
supabase secrets set ANTHROPIC_API_KEY=sk-ant-...
supabase functions deploy chat --no-verify-jwt
```

Optional secrets: `BRAINCH_CHAT_MODEL` (default `claude-opus-5-5`) and `BRAINCH_CHAT_EFFORT`
(default `low`). See [chat-api.md](chat-api.md).

## 2. OAuth (so Claude and ChatGPT can connect)

In the dashboard, go to **Authentication → OAuth Server**:

* Enable the OAuth 2.1 server.
* Enable **dynamic client registration** (Claude and ChatGPT register themselves) and require user approval for every client.
* Set the **authorization path** to the consent page (see below).

Redirect URIs the clients use:

* Claude apps: `https://claude.ai/api/mcp/auth_callback`
* Claude Code: a loopback on any port (`http://localhost:<port>/callback`, `http://127.0.0.1:<port>/callback`)

Discovery works like this. An unauthenticated call to `…/functions/v1/mcp` returns `401` with `WWW-Authenticate: Bearer resource_metadata=".../functions/v1/mcp/.well-known/oauth-protected-resource"`. That document names `…/auth/v1` as the authorization server.

### The consent page (`web/oauth/consent/`)

A static page, published to GitHub Pages by `.github/workflows/pages.yml` on every push to `main` that touches `web/`. It signs you in with Apple or an email link, shows which app is asking and where it will send you back to, then calls `approveAuthorization` or `denyAuthorization`.

One-time settings:

* GitHub: **Settings → Pages → Source: GitHub Actions** (Pages on a free plan needs a public repo).
* `web/config.js`: the project URL plus the **anon/publishable** key. That key is public by design, so never put the service-role key here.
* Supabase **Authentication → URL Configuration**:
  * Site URL: `https://bilguunone.github.io/brainch`
  * Redirect URLs: add `https://bilguunone.github.io/brainch/**`
* Supabase **Authentication → OAuth Server → Authorization Path**: `/oauth/consent/`

Once your own account exists, consider turning off new sign-ups (**Authentication → Providers → Email**). Other people's data would be isolated by RLS anyway, but there's no reason to let strangers in.

### Sign in with Apple on the consent page

1. In Apple Developer, associate a web Services ID with Brainch’s primary App ID. Register domain `gkawenldwpjgkhdwlvir.supabase.co` and return URL `https://gkawenldwpjgkhdwlvir.supabase.co/auth/v1/callback`.
2. In Supabase Authentication → Providers → Apple, put the Services ID first in Client IDs and retain the native bundle IDs. Set the Apple OAuth client secret using the [Supabase guide](https://supabase.com/docs/guides/auth/social-sign-in/auth-apple). Rotate it every six months. Keep secrets and signing keys out of the repository.
3. Set `appleWebSignIn` to `true` in `web/config.js` and publish the page. Start a fresh connection from ChatGPT. Check that Apple returns to the original request and that the signed-in account matches the native app before granting access.

## 3. Add the connector

* **Claude:** Settings → Connectors → Add custom connector → `https://<ref>.supabase.co/functions/v1/mcp`
* **ChatGPT:** developer mode → add a connector with the same URL. Read tools are marked `readOnlyHint`, so only `propose` asks for confirmation.

## What agents can and can't do

| | Your app session | Agent (OAuth client token) |
|---|---|---|
| Read `normal` memories | yes | yes |
| Read private / health / financial / intimate | yes | no (RLS) |
| `propose` | lands directly | goes to the Inbox as `pending` |
| `review` (Keep / Nope) | yes | refused |
| Write tables directly | no | no |

The app tells the two apart by the `client_id` claim that Supabase puts in OAuth-issued tokens.

## Free tier warning

Free projects pause after about a week with no activity, and a paused project silently breaks the connector. Move to Pro before you depend on it.
