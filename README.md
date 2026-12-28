# Puente Railway Flutter SDK

[![pub package](https://img.shields.io/pub/v/puente_railway.svg)](https://pub.dev/packages/puente_railway)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/licenses/MIT)

Official Dart/Flutter SDK for **Puente Railway** — the Solana + Etherfuse
settlement rail behind [Pesito](https://github.com/Aztlan-Software/pesito).
Send USD → MXN remittances, fetch quotes, look up CLABE bank routing,
verify webhooks, and stream transfer state from one clean Dart API.

Pure-Dart core: works in Flutter (mobile + web + desktop), in pure-Dart
servers (CLI tooling, Cloud Functions), and in tests with **no
network**.

```dart
final puente = PuenteClient.mock();  // or PuenteConfig.testnet(...)
final result = await puente.remittance.send(
  sourceAmount: Money.fromDecimal('100.00', Currency.usd),
  targetCurrency: Currency.mxn,
  receiverClabe: '012180012345678901',
  receiverName: 'María García López',
);
await for (final t in puente.remittance.watch(result.transfer.id)) {
  print('${t.id}: ${t.status.wire}');
}
```

## Why this SDK

The SDK's design takes inspiration from
[`flutter_rust_bridge`](https://pub.dev/packages/flutter_rust_bridge):

* **Clean typed boundary** between Flutter/Dart and the Puente Rust
  backend. Every model mirrors a Rust type 1:1 — `Currency`, `Money`,
  `Transfer`, `Quote`, `Account`, `ClabeInfo`.
* **Async-first, stream-based.** Resource methods return `Future`s;
  long-running operations (transfer lifecycle) return `Stream`s.
* **Strong type safety.** No `dynamic` in the public API. Currency
  mismatches throw at compile-time-ish (instant `StateError`).
* **Predictable error mapping.** Every failure path is a subclass of
  `PuenteException`; one `catch` covers them all.
* **Tested.** 104 unit + integration tests under `dart test`. The
  `MockTransport` runs the entire `quote → transfer → watch` flow
  offline, deterministically, in milliseconds.

## Install

```bash
flutter pub add puente_railway
```

## Quick start

### Offline demo (no API key, no network)

```dart
import 'package:puente_railway/puente_railway.dart';

void main() async {
  final puente = PuenteClient.mock();

  // CLABE lookup
  final bank = await puente.clabe.lookup('012180012345678901');
  print('${bank.bankName} (valid=${bank.valid})');

  // Quote
  final quote = await puente.quotes.create(
    sourceAmount: Money.fromDecimal('100.00', Currency.usd),
    targetCurrency: Currency.mxn,
  );
  print('${quote.sourceAmount} → ${quote.targetAmount}');

  // Transfer
  final transfer = await puente.transfers.create(
    quoteId: quote.id,
    receiverClabe: bank.clabe,
    receiverName: 'María García López',
    memo: 'Para la familia',
  );

  // Watch lifecycle
  await for (final t in puente.transfers.watch(transfer.id)) {
    print('${t.id}: ${t.status.wire}');
    if (t.status.isTerminal) break;
  }

  puente.close();
}
```

### Real backend (testnet)

In an app (Flutter mobile or web), authenticate with the signed-in user's
own ID token through `tokenProvider`. The SDK calls it on every request
attempt, so a refreshed token is always used:

```dart
final puente = PuenteClient(
  config: PuenteConfig.testnet(
    tokenProvider: () async =>
        (await FirebaseAuth.instance.currentUser!.getIdToken())!,
    merchantId: 'merchant_pesito',
  ),
);
```

Under the Puente API contract, a request authenticated with a user's ID
token acts only for that user: a request that names a different user (a
sender, a payer, a `user_id`) is refused. An app should never hold a
merchant key.

On a server, pass a merchant key instead:

```dart
// Server-side code only.
final puente = PuenteClient(
  config: PuenteConfig.production(
    apiKey: Platform.environment['PUENTE_API_KEY']!,
    allowSecretKeyInThisProcess: true,
  ),
);
```

`PuenteConfig` refuses a live key (`sk_live_…`) in any environment, and
any `sk_` key for `production`, unless `allowSecretKeyInThisProcess: true`
is passed. A Flutter app (debug, profile and release, and under
`flutter test`) and every web build ignore that flag and refuse the key:
anyone can extract a string from an app bundle, and a merchant key acts
for every user of the merchant. Only server-side Dart (the VM without
`dart:ui`) honours it. The key never appears
in an error message or in `PuenteConfig.toString()`.

`baseUrlOverride` must be `https://` (or `http://` to a loopback host for
local development) with no userinfo, query or fragment. The SDK never
follows an HTTP redirect, so a credential is only ever sent to the host
you configured. On the Dart VM (iOS, Android, desktop, servers) a 3xx
surfaces as an `ApiException` and is not retried. On the web the browser
fails a redirected request without showing the 3xx, so it surfaces as a
`TransportException` and is not retried either (on the web the SDK does
not retry any such opaque browser failure; timeouts, `429` and `5xx` are
still retried). A timed-out attempt is aborted, and a
`TransportException` names the method and host but never the request's
path or query.

The four `PuenteEnvironment` values map to:

| Environment   | Base URL                                       | Purpose                                  |
|---------------|------------------------------------------------|------------------------------------------|
| `mock`        | n/a (in-memory)                                | Offline demos, unit tests                |
| `testnet`     | `https://api-testnet.puenterailway.com/v1`     | Puente devnet — Solana devnet + Etherfuse sandbox |
| `sandbox`     | `https://api-sandbox.puenterailway.com/v1`     | Stable staging                           |
| `production`  | `https://api.puenterailway.com/v1`             | Real money                               |

Override the base URL with `PuenteConfig(baseUrlOverride: ...)` when
pointing at a local `puente-api` binary (set
`PUENTE_ENABLE_DEMO_ROUTES=1` on the server to mount the demo
routes).

## Money + currency

```dart
const tenBucks = Money.fromMinor(1000, Currency.usd);   // 10.00 USD
final fifty = Money.major(50, Currency.usd);             // 50.00 USD
final fee = Money.fromDecimal('1.99', Currency.usd);     // 1.99 USD

print(tenBucks + fifty);            // "60.00 USD"
print(tenBucks - fee);              // "8.01 USD"
print(tenBucks + Money.major(50, Currency.mxn));  // throws StateError
```

`Money` uses **integer minor units only**. Decimal strings are parsed
with integer math, never `double.parse`, so `0.1 + 0.2` is exactly
`0.30`.

## Balances and moves

A person can hold more than one currency, and move money between their own
balances: dollars, pesos and reais. `client.balances` reads them, prices a
move and makes it.

```dart
for (final b in await puente.balances.list(userId: me)) {
  // `available` is null for a currency this SDK does not know. The money is
  // still there: say so, do not leave the row out.
  print(b.available ?? '${b.availableMinor} of ${b.currencyCode}');
}

final quote = await puente.balances.quoteMove(
  userId: me,
  amount: Money.major(25, Currency.usd),   // what leaves
  into: Currency.mxn,
);
// Show quote.sourceAmount, quote.fee and quote.targetAmount, then:
final moved = await puente.balances.move(userId: me, quoteId: quote.id);
print(moved.status.wire);                  // "settled"
```

* An emptied balance is listed at 0; a currency never used is absent. A
  failed `list` is not "no balances": keep the last known figures. An answer
  that cannot be right (no list, an amount with a fraction, a wrong minor
  unit, the `user_id` of another person) is a `DecodeException`, never a
  shorter list.
* An amount can be below 0. It is handed over as it came (`availableMinor`,
  and `available` as `Money`): you decide how to show it.
* The price holds for two minutes and pays for one move. The amount that
  leaves is always the fixed side, so a whole balance moves to exactly 0.
* The price is the server's: the SDK decides no fee. Show `quote.fee` and
  `quote.totalCost` as they came, and do not assume that a move costs
  nothing.
* `quoteMove` hands over only the price of the move that was asked for:
  another kind, amount or currency is a `DecodeException`. So is an answer
  that cannot be a price: nothing that arrives, a fee below 0, a total cost
  that is absent or below the amount that leaves.
* **`quotes.create` between two currencies is a bank payout**, with its fee
  (US$1.00 by default). It never prices a move.
* The backend has rates for a move only with its mock vendors (local and
  devnet). Elsewhere the price is refused with `unsupported corridor`. USDC
  cannot be moved.
* `Quote.arrival` (`"immediate"`) and `Quote.cancellable` say what the server
  knows of a payment. When one is `null`, or a word you do not know, show
  nothing about it. A bank payout is `cancellable` only while its transfer is
  `pending`: do not promise more than "until it is on its way to the bank".
* A move also sends the webhook `transfer.settled`, with `kind:
  "balance_move"`. Leave it out when you add up payments.

### When the answer to a move is lost

One quote moves money once, whatever the key. So after a timeout, a dropped
connection or a 5xx, make **the same call again**: same quote, same default
key. That is safe at any age. Never price again while the first move is not
settled, or the money can move twice.

**The SDK sends a move once.** It never repeats `move` by itself, whatever
`PuenteConfig.maxRetries` says: not after a lost answer, a 429 or a 5xx. A
refusal of a repeat would look like the answer to the first request, which
can still arrive and move the money. So the answer you get is the answer to
the request you made, and you know which column of the table applies. Make
the repeat yourself, and after a `RateLimitException` wait for its
`retryAfter` first (an hour for `limit_reached`). `quoteMove` and `list` are
repeated as any other call is.

| Answer to `move` | On the first call | After a lost answer |
|---|---|---|
| a `Transfer` | it moved | it moved |
| 409 `quote_already_used` (`body['transfer_id']`) | it moved | it moved |
| 409 `quote_expired` (`StaleQuoteException`) | it did not | it did not: price again |
| 404 `quote_not_found` (an id that nobody has, or the quote of another person) | it did not | it did not: price again |
| any other refusal with a `code`: 422 `insufficient_funds`, 429 `limit_reached`, 403 `kyc_required`, 451 `compliance_review`, the location ones | it did not | **not proven yet**: show it, and ask once more when the quote's two minutes are over |
| 429 `payment_in_progress`, a 5xx, `TransportException` | not known: make the same call again | not known: make the same call again |
| an `ApiException` with no `code`, whatever its status: the 409 in plain text "A request with this Idempotency-Key is already in progress" (the first request is still running), the page of a proxy | not known: make the same call again | not known: make the same call again |
| `DecodeException`: a 2xx that cannot be read, or that is not a settled move of this quote | not known: make the same call again | not known: make the same call again |

A 401 or 403 on a repeat says nothing about the first call. A 409
`idempotency_key_reused` is a bug in the caller, on either. When a
`DecodeException` stays, read the balances and report its `requestId`.

The quote of another person is `quote_not_found`, as an id that nobody has. A
person's own quote of another kind is 422 `quote_purpose_mismatch`, and a
person's own quote priced under another of their own ids is 422
`quote_party_mismatch`: in both, the money did not move.

`move` refuses a quote id that cannot go into a header before it sends
anything (`InvalidArgumentException`): an empty one, or one with a space, a
control character, `/`, `\`, `%`, `?`, `#` or a character that is not ASCII.

## Webhook verification

`WebhookVerifier` is **server-side only** (since 0.3.0 it ships in
`package:puente_railway/server.dart`, not the main barrel) — webhook
HMAC secrets must never be embedded in a mobile app. It accepts both
signature formats Puente uses on the wire:

* **Stripe-style** (`t=<unix_seconds>,v1=<hex>`) — Puente's outbound
  merchant webhooks.
* **Raw hex** (`X-Signature: <hex>`, optionally `sha256=` prefixed) —
  Puente's inbound Etherfuse events.

```dart
import 'package:puente_railway/server.dart';

const verifier = WebhookVerifier(secret: 'whsec_...');

try {
  final event = verifier.constructEvent(
    payload: rawBody,
    signature: signatureHeader,
  );
  if (event.type == WebhookEventType.transferSettled) {
    // ...
  }
} on WebhookException catch (e) {
  switch (e.reason) {
    case WebhookFailureReason.staleTimestamp:
      // skewed clock or replay attempt
    case WebhookFailureReason.signatureMismatch:
      // bad HMAC
    default:
      // log + 400
  }
}
```

The compare is **constant-time** on the decoded byte arrays — no
timing oracle. The `t` timestamp window is configurable via
`tolerance:` (default 5 min). Inject `package:clock` for deterministic
tests:

```dart
withClock(Clock.fixed(DateTime.parse('2026-01-01T00:00:00Z')), () {
  final event = verifier.constructEvent(payload: body, signature: sig);
});
```

## Idempotency

Every money-moving call accepts an optional `idempotencyKey`. When
omitted, the SDK generates a UUIDv4 and forwards it as the
`Idempotency-Key` header. Puente caches the response keyed on
`(merchantId, idempotencyKey)` so retries don't double-charge.

```dart
// First call — SDK generates a key.
final a = await puente.transfers.create(...);

// Retry with the same key — server returns the cached response.
final b = await puente.transfers.create(
  quoteId: ...,
  receiverClabe: ...,
  receiverName: ...,
  idempotencyKey: 'my-stable-key',
);
```

`balances.move` is the exception: its default key is `move-<quoteId>`, not a
random one, so the same call is the same request, also after a restart of the
app. Do not pass another key for the same quote.

## Errors

| Class                  | Triggered on                                            |
|------------------------|---------------------------------------------------------|
| `AuthException`        | HTTP 401 / 403                                          |
| `ValidationException`  | HTTP 422 (with `fieldErrors` map)                       |
| `RateLimitException`   | HTTP 429 (with `retryAfter`)                            |
| `ApiException`         | Any other non-2xx                                       |
| `TransportException`   | No answer (timeout, DNS, TLS, dropped connection)       |
| `DecodeException`      | A 2xx that cannot be read, or is not what was asked for |
| `WebhookException`     | Signature verification failed                           |
| `PuenteException`      | Root of the hierarchy — catch this to cover all paths   |

A `TransportException` does not mean that nothing happened: after a timeout
or a dropped connection the server may have done what was asked. Send the
same request again with `e.idempotencyKey`, or read the state again when the
call takes no key.

The transport retries 429 + 5xx and lost answers with exponential backoff +
jitter, honoring `Retry-After`. Errors thrown after the retry budget
exhausts are surfaced verbatim — never swallowed. Three calls are never
retried. `cards.unfreeze`, and `cards.setControl` with `allowed: true`, carry
no key, and a late copy could undo a newer freeze or block. `balances.move`
is sent once so that you always see the first answer: make the same call
again yourself (see "When the answer to a move is lost").

## Observability

```dart
class StdoutObserver extends PuenteObserver {
  const StdoutObserver();
  @override
  void onResponse(PuenteResponseEvent e) {
    print('${e.method} ${e.url} → ${e.statusCode} '
        '(${e.elapsed.inMilliseconds}ms, attempt ${e.attempt})');
  }
}

final puente = PuenteClient(
  config: PuenteConfig.testnet(tokenProvider: () async => idToken()),
  observer: const StdoutObserver(),
);
```

`Authorization`, `Idempotency-Key` and `X-Puente-User-Id` headers are masked
before they reach the observer, and so is the user id in a URL
(`/users/***/balances`, and the `user_id` of a query). Your own idempotency keys are not: put
no user id in them.

A server, or a proxy, can repeat the id of the person a call acts for. For
the calls that send `X-Puente-User-Id` (`client.balances` and
`client.cards`), the SDK writes `***` in its place in the message and the
field errors of an exception, in the cause of a `DecodeException` of
`client.balances`, and in a request id, the one an observer sees included
(`req_<id>` becomes `req_***`).

This has limits. Calls that name a person in the body or the query are not
covered: `client.deposits`, `client.transfers` and
`client.onboarding.createApplicant`. The text of their exceptions is the
server's, as it came. In a message the id is hidden where it stands as a
whole word: in another letter case, encoded, or inside a longer word it
stays. `ApiException.code` and `ApiException.body` are never changed, so
text that a server sends in place of a code stays in `code` (which
`ApiException.toString()` prints): do not log a body whole.

## Architecture

```
PuenteClient (facade)
 ├── PuenteConfig (env + tokenProvider | server apiKey + merchantId + timeout + retry)
 ├── PuenteTransport (abstract) ── HttpTransport | MockTransport | <custom>
 ├── Resources (typed)
 │    ├── QuotesResource
 │    ├── TransfersResource
 │    ├── AccountsResource
 │    ├── BalancesResource (balances, and moves between them)
 │    └── ClabeResource
 ├── PuenteRemittance (high-level: quote → transfer → watch)
 ├── WebhookVerifier
 └── PuenteObserver (logging + tracing hooks)
```

The transport layer is fully abstract — write your own
`PuenteTransport` to record real traffic for golden tests, or to
swap in a proxy. See [`docs/contract-status.md`](docs/contract-status.md)
for what each Puente backend route currently serves.

## Security boundary

This package is a typed client only: it holds **no secrets, credentials,
or fee/FX math** — CI enforces this via `tool/no_secrets_audit.sh` (SRS
FR-9), which also checks repository hygiene, a runtime-dependency
allowlist and APIs the SDK must never use; `tool/no_secrets_audit_selftest.sh`
proves each check still fires. `sk_` API keys are server-side only; apps
authenticate with `tokenProvider` and the user's ID token instead (see
above).

Other guard rails: `PuenteClient.withTransport` refuses a `MockTransport`
behind a production config (and in any release build), and
`kyc.sendMockEvent` / `deposits.sendMockEvent` throw unless the client
targets the `mock` or `testnet` environment. `WebhookVerifier` accepts
only the timestamped `t=…,v1=…` signature unless `allowLegacyRawHex: true`
is passed.

## Contributing

```bash
dart pub get
dart analyze
dart test
dart format .
```

The `MockTransport` (dev-only fixtures, importable from
`package:puente_railway/testing.dart` since 0.3.0) is deterministic
given a fixed `seed:` — useful for reproducing test failures. Open issues at
<https://github.com/Aztlan-Software/puente-flutter-sdk/issues>.

## License

MIT. See [LICENSE](LICENSE).
