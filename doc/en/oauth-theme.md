# OAuth browser theme exchange

OAuth clients can carry a browser theme preference through sign-in. The optional
`theme` request field accepts `light`, `dark` or `auto`. Automatic mode follows
the browser's operating-system preference, including later changes. Clients
whose local name is `system` map it to `auto`; they send the preference rather
than its current light or dark appearance.

A client that accepts the response extension also sends `theme_return=1`.
Providers must retain this capability separately from the theme selector and
its defaults. A legacy client must not acquire it merely because the provider
shows theme controls. Only the exact scalar `1` enables the response extension.

For an opted-in successful authorization, the provider can return a `theme`
field with the current selected preference. The client applies it after its
existing state validation and successful token exchange. An absent or invalid
response value preserves the initiating preference. Errors, cancellation,
expired or replayed state and failed token exchange never apply a response
theme. Store the initiating preference with the pending transaction for retry;
do not encode it inside OAuth state or change redirect URI validation.

## Ruby provider hook

`HaveAPI::Authentication::OAuth2::Config#authorization_response_params` receives
the keyword arguments `sinatra_params:`, `oauth2_request:` and `auth_result:`.
Its default is `{}`. It runs only after complete successful authorization,
for both GET/SSO and POST. A provider that supports theme exchange can return
`{ theme: 'dark' }`, for example, only after checking the client's return
capability and normalizing the selected preference.

HaveAPI accepts only a hash with one `theme` key (symbol or string) whose value
is one of the three strings. Other results are ignored. The extension applies
to that success response only; it cannot override `code`, `state`,
`session_state`, the response mode or the verified redirect URI. Error responses
remain unchanged. No token response fields or API action declarations change.

## Compatibility and storage

Old clients receive no new response field when they omit the capability. New
clients talking to a provider without this extension retain their initiating
preference. In particular, clients with strict callback query parsing must
support the field before opting in.

Theme storage contains only cosmetic preferences. Keep credentials, tokens,
OAuth state and return destinations out of it. Guard optional browser storage:
denied local storage must leave appearance controls and the current sign-in flow
usable. Authentication's own state and cookie requirements still apply.

The [documentation client](documentation-oauth.md) uses this exchange without
changing its documentation session's authentication scope.
