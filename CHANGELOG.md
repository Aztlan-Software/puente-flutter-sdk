# Changelog

## Unreleased - deposits: signing requests

- `EvmTransactionSigningRequest` and `EvmErc20ApprovalSigningRequest` are
  checked when they are read. `deposits.prepare` throws a `DecodeException`
  when `from` or `to` is not `0x` and 40 hex digits, `data` is not `0x` and
  whole bytes of hex, `chain_id` is not a whole number above 0, or a quantity
  that is present (`value`, `gas_limit`, a fee cap, `amount_minor`) is not an
  unsigned decimal string or a `0x` hex string. A missing address or call
  data used to be read as an empty string, a chain id that could not be read
  as 0, and a quantity given as a JSON number as its digits.
- A call that reads a session (`retrieve`, `list`, `watch`, and the others
  that answer with a `DepositSession`) does not fail for such a request: the
  deposit can still be shown and followed. The request is handed over in
  `approval` or `transaction` as an `UnknownSigningRequest` with its payload
  as it came. Its `type` is still the EVM one, and it is not a request to
  sign.
- `0x` alone is still call data for a transaction, and not for an approval.
  A chain id is still read from a JSON number or from its digits as a string.
  Requests of the Solana type and of an unknown type are read as before.
- Docs: the quantity fields of an EVM signing request (`value`, `gasLimit`,
  the fee caps) are unsigned decimal strings, as the backend built them. A
  wallet's `eth_sendTransaction` takes `0x` hex quantities, so the caller
  encodes each one at the wallet boundary. The docs used to say that they go
  to the wallet as they are. The SDK has no encoder.
- The signing request classes have a `toString` that gives the type and the
  chain id (the network for Solana, the type alone for an unknown one), and
  no address, call data or amount.

## Unreleased - moves: one request, and answers that cannot be right

Fixes from the review of `client.balances` on 2026-12-28.

- **`balances.move` is sent once.** The SDK no longer repeats it by itself
  after a lost answer, a 429 or a 5xx, whatever `PuenteConfig.maxRetries`
  says. With the default of 3, the refusal of a repeat (`insufficient_funds`,
  for one) was thrown as if it answered the first request, which could still
  arrive and move the money. The caller now always gets the first answer, and
  makes the same call again itself: same quote, same key. `quoteMove` and
  `list` are repeated as before.
- `quoteMove` also refuses, with a `DecodeException` that keeps the
  idempotency key, an answer that cannot be a price: an amount that arrives
  of 0 or less, a fee below 0 (the total fee, or an item of the fee
  breakdown), a total cost below the amount that leaves, and an id that
  `move` could not send.
- **The SDK decides no fee.** `quoteMove` hands over a price with a fee above
  0, or with a total cost above the amount that leaves, as it came. Show
  `quote.fee` and `quote.totalCost`, and do not assume that a move costs
  nothing.
- On the web, `Quote.fromJson` refuses an amount past 2^53 in the current
  wire shape, as `Money.fromJson` already did in the legacy one: the number
  has lost precision before the SDK sees it. `FeeBreakdown.fromJson` does the
  same for the four amounts of a fee breakdown. Every call that reads a
  quote, a transfer or a receipt gets a `DecodeException` for it.
- `move` also refuses, with a `DecodeException` that keeps the key, a
  `Transfer` that is not `settled`, or whose `transferType` is not
  `balance_move`. An answer with no `transferType` is still accepted.
- `move` checks the quote id whatever the key is, and also refuses a space
  and a character that is not ASCII: the id goes into the `Idempotency-Key`
  header. It is an `InvalidArgumentException`, before anything is sent.
- A balance below 0 is handed over as it came (`PuenteBalance.availableMinor`,
  and `available` as `Money`): the caller decides how to show it. A fraction,
  a number given as a string, and wrong decimals for a known currency are
  refused as before.
- `balances.list` refuses, with a `DecodeException`, an answer whose
  `user_id` is not the person that was asked for. An answer with no `user_id`
  is still accepted.
- **The backend's answer to another person's quote changes in the same
  release.** `POST /v1/balance-moves` with it is `404 quote_not_found`, as an
  id that nobody has. It was `422 quote_party_mismatch`, or `422
  quote_purpose_mismatch` for the other person's payment quote. A person's
  own quote of another kind is still `422 quote_purpose_mismatch`. The
  backend sends `quote_party_mismatch` for a move in one case only: the
  person's own quote, priced under another of their own ids than the one the
  call names. The SDK reads it as it reads any code: the money did not move.
- `MockTransport` follows:
  - A move on another person's quote is `404 quote_not_found`. The mock knows
    whose a quote is when the request that priced it named a person.
  - **Final answers stay final.** After `refuseNextMoveWith =
    'quote_expired'` the quote stays expired, after `'quote_not_found'` it is
    gone, and `'quote_purpose_mismatch'` and `'invalid_request'` repeat for
    that quote. Each used to be given once, and the same quote then moved.
  - `refuseNextMoveWith = 'in_progress'` plays a first request that is still
    running under the same key: `409` in plain text, with no `code`. `move`
    throws it as an `ApiException` with `statusCode` 409 and no `code`.
  - `refuseNextMoveWith = 'quote_party_mismatch'` is now an `ArgumentError`.
  - `POST /transfers` with a quote that has paid answers `409
    quote_already_used` at any age. Once the quote's two minutes were over it
    answered `quote_expired`.
- **The id of the person a call acts for stays out of the message of an
  exception, and out of an observer's events, when the server repeats it.**
  A refusal such as `"user <id> is blocked"` used to put the id into
  `ApiException.message`, and so into logs. For every call that sends
  `X-Puente-User-Id` (`client.balances`, `client.cards`), the SDK now writes
  `***` in place of the id in the message and the field errors of the
  exception, and in a request id, in exceptions and in
  `PuenteResponseEvent.requestId`. A cause of a `DecodeException` of
  `client.balances` that quotes the id is kept as its text, with `***`. In a
  request id the id is replaced wherever its characters stand: `req_<id>`
  becomes `req_***`. The SDK's own message for an answer that says nothing
  (`HTTP <status>`) is left as it is.
- **What stays.** A call that names a person in the body or the query is
  not covered (`client.deposits`, `client.transfers`,
  `client.onboarding.createApplicant`): the text of its exceptions is the
  server's, as it came. In a message the id is hidden where it stands as a
  whole word: in another letter case, encoded, or inside a longer word it
  stays.
  `ApiException.code` and `ApiException.body` are never changed, so text
  that a server sends in place of a code stays in `code`, and in
  `ApiException.toString()`, which prints the code.
- Docs: the table of answers to `move`, in the README and on the method, has
  a row for a `DecodeException` and one for an `ApiException` with no `code`.
  Both mean "not known: make the same call again". The class doc of
  `DecodeException` says that a move may be made again.
- Tests: `test/support/move_contract.dart` also holds the answers after a
  quote's expiry. The mock moves its clock for them; the live test waits two
  minutes when `PUENTE_LIVE_WAIT_FOR_EXPIRY=1` is set.
  `test/security/moves_2026_12_28_test.dart` plays a hostile or broken server
  against `list`, `quoteMove` and `move`.

## Unreleased - balances, and moves between them

- New `client.balances` (`BalancesResource`):
  - `list` reads what a person holds, one `PuenteBalance` for each currency
    that ever had money. A currency this SDK does not know is kept, with
    `currency == null`; a wrong minor unit is a `DecodeException`.
  - `quoteMove` prices a move between two of the person's own balances
    (`POST /v1/quotes` with `delivery: "own_balance"`). It always fixes the
    amount that leaves, and refuses an answer that priced something else.
  - `move` makes it (`POST /v1/balance-moves`). The default key is
    `move-<quoteId>`, and it never refuses an expired quote by itself: the same
    call can be made again at any age after a lost answer, and moves the money
    once. The README has the table of what each answer proves.
- **`quotes.create` between two currencies is a bank payout** (US$1.00 by
  default on the backend), as it always was. It never prices a move.
- **Needs a backend with these routes.** An older one refuses the price, or
  answers it with another kind of quote, which `quoteMove` does not hand over.
  A rate exists only with the backend's mock vendors.
- `Quote.arrival` and `Quote.cancellable`, both nullable, read when the server
  sends them. `null` means that the server did not say.
- `MockTransport` serves the three routes, with a ledger of its own:
  `creditBalance` and `balanceOf`, `moveLimitMinor`, `refuseNextMoveWith` (one
  refusal by its code) and `loseNextMoveAnswer` (the money moves, the answer
  does not arrive). Only moves touch these balances: payments and deposits in
  the mock leave them alone. Its quotes between wallets now carry `arrival:
  "immediate"` and `cancellable: false`, and a bank payout `arrival: null` and
  `cancellable: true` (true only while the transfer is `pending`), as the
  backend answers.
- The mock and a real backend are held to one list of answers to a move
  (`test/support/move_contract.dart`): the order of the checks, the codes, the
  bodies, the replay of a key.
- In the mock, `409 idempotency_key_reused` and `403 user_mismatch` now have
  the backend's body, with the code in `code`. `ApiException.code` reads the
  same as before.
- `HttpTransport` hides the user id in a URL from observers:
  `/users/***/balances`, and the `user_id` in the query of `deposits.list`.
- The comments that said the backend has no reais and serves no transfers were
  out of date, and are corrected.

## Unreleased - the confirmed prices in the mock

- `MockTransport` now adds no fee to a quote in two currencies
  (`cross_border`), as it added none in one. It used to add US$1.00, the
  backend's default. The price list confirmed on 2026-12-26
  (Aztlan-Software/Puente issue 111) is $0 with no exchange margin between
  Pesito accounts, and $0 for a standard withdrawal.
- **Ahead of the backend.** Until issue 111 is done, the live backend still
  adds US$1.00 to that same quote by default. An app must show the fee the
  quote carries and never assume there is none.
- A change of region converts the whole balance, for the same reason.
- `MockTransport(crossBorderFlatFeeUsdMinor: 100)` brings the fee back, for a
  test of what an app shows when a quote carries one. It replaces the constant
  `crossBorderFlatFeeUsdFixtureMinor`.
- The price of an instant withdrawal is not in the mock: the backend has no
  standard or instant choice yet, so there is no shape to copy. The mock does
  not have the backend's `p2p_fx` type either (two accounts in two
  currencies): its one *payment* quote in two currencies is `cross_border`,
  which pays out to a CLABE. A move between two balances of one person is
  priced on its own (see the section above).

## Unreleased - cards

- New `client.cards` (`CardsResource`): `issue`, `list`, `retrieve`,
  `freeze`, `unfreeze` and `cancel` a person's virtual card through
  `/v1/cards`. The backend issues test cards only (`PuenteCard.isTest`), and
  answers `cards_unavailable` when it has no card issuer.
- `cards.setControl` blocks one kind of payment, or allows it again:
  `international`, `online` or `contactless`. `PuenteCard.controls` lists the
  ones the card's issuer can block; show no others.
- `PuenteCard` never holds a card number, a security code or an expiry date.
  When `changingTo` is set, the card may already be in that state: never show
  it as frozen because `status` says so. The same goes for a control that is
  recorded as blocked.
- `cards.unfreeze`, and `cards.setControl` with `allowed: true`, are sent once
  and never retried by the SDK: a late copy could undo a newer freeze or
  block. `PuenteRequest.autoRetry` (default `true`) is the switch.
- `MockTransport` serves the same routes; `cardsEnabled = false` turns them
  off. With `actingUserId` set, a card call for another person is refused with
  `403 user_mismatch`, as the backend does for a user's own token.
- `HttpTransport` hides the value of `X-Puente-User-Id` from observers: it can
  be the digits of a phone number.

## Unreleased - Brazil's identity check in the mock

- `MockTransport` answers `residence_country: BR` with a supported policy,
  mirroring `kyc::policy` 2026-12-22.1: region `br`, corridor `br_br`, four
  documents (`brazilian_id`, `cnh`, `brazilian_passport`, `crnm`), a required
  `cpf`, and the `terms_of_service` and `aviso_de_privacidade` disclosures.
  Every document is `requires_legal_review`, so an approval always goes to
  manual review.
- `missing` now names `sensitive_identifier` for a `required` identifier too;
  the mock only knew `required_one_of`, which is all the US uses.
- A `cpf` must be a real CPF, as the backend requires: after dropping ASCII
  spaces around it, the value is 11 digits or `ddd.ddd.ddd-dd`, the digits are
  not all equal, and both check digits are valid (mod 11). Anything else,
  including a tab or a separator in another place, gets 422
  `invalid_identifier_value`. Other identifier types are unchanged.
- Each region has its own disclosure version: BR reports `2026-12-22.1`
  (`MockTransport.kycDisclosureVersionBr`) on the policy and on each
  disclosure; US and MX keep `2026-07-07.1`
  (`MockTransport.kycDisclosureVersion`). Consent is checked against the
  version of the policy for the current residence; any other version gets 409
  `stale_disclosure_version`.
- A profile update that changes `residence_country` clears the stored
  consent, and clears the stored corridor and document unless the same
  request sends new ones. `missing` then names `transfer_corridor` and
  `document`, and wallet readiness names `consent_required`.
- A mock `approve` ends in `manual_review` when the applicant's region is
  `br` or the profile is no longer complete for its current policy, whatever
  the review flag says. This mirrors the recheck in the backend's session
  transition.
- No model changed: the document and identifier types were strings already. A
  client that treated Brazil as unsupported gets a real policy now.

## Unreleased - security fixes from the 2026-12 pen test

Behaviour changes an app or server using the SDK can notice:

- `PuenteConfig` refuses a live key (`sk_live_…`) in any environment, and
  any `sk_` key for `production`, unless `allowSecretKeyInThisProcess: true`
  is passed (server-side code only). A Flutter app in any build mode
  (debug, profile, release, and `flutter test`) and every web build refuse
  them even with the flag; only server-side Dart (the VM without `dart:ui`)
  honours it. The prefix check ignores case and surrounding whitespace.
  Apps authenticate with `tokenProvider` and the user's ID token.
  `sk_testnet_…` on testnet is unchanged.
- `baseUrlOverride` must be `https://` (or `http://` to loopback) with no
  userinfo, query or fragment; any other scheme is refused.
- `HttpTransport` never follows a redirect. On the Dart VM (iOS, Android,
  desktop, servers) a 3xx becomes an `ApiException` and is not retried. On
  the web the browser fails a redirected request without exposing the 3xx,
  so it becomes a `TransportException`, and it is not retried: on the web
  the SDK no longer retries any opaque `fetch` failure (a refused redirect,
  a CORS refusal and a network failure look the same there). Timeouts,
  `429` and `5xx` are still retried on every platform.
- A timed-out attempt is now aborted (`package:http`'s `AbortableRequest`),
  so its connection and partly read body are released. The minimum
  `package:http` is now `1.5.0`.
- `TransportException.message`, `.cause` and `toString()` no longer contain
  the request's path or query (a CLABE, a `user_id`); they keep the method
  and host. A `ClientException` cause is now a copy whose `uri` holds only
  scheme, host and port, so it is no longer a `SocketException` too; any
  other non-timeout cause is an opaque error naming the original type.
- `WebhookVerifier` accepts only `t=…,v1=…` unless
  `allowLegacyRawHex: true`; an out-of-range or signed timestamp is a
  `WebhookException`, never a `RangeError`.
- Error bodies of any shape surface as typed exceptions; a top-level or
  nested `code` field now fills `ApiException.code`.
- `Money` `+`, `-`, unary `-`, `Money.major` and `Money.fromDecimal` throw
  `RangeError` on overflow (and past 2^53 on the web); on the web
  `Money.fromJson` refuses an amount past 2^53 with a `FormatException`.
  These web paths are now tested in Chrome.
- On the web, `Money.fromDecimal('-0', …)` and `-Money.zero(…)` produced a
  JavaScript negative zero that printed and JSON-encoded as `-0.0`; both
  now give `0`. (On the web, a JSON amount written `100.0` or `1e3` is
  still read as the integer it equals: the browser's JSON decoder cannot
  tell them apart.)
- `PuenteClient.withTransport` refuses a `MockTransport` behind a
  production config, and in any release build. `dart.vm.product` is also
  set by `dart compile exe` and AOT test runs, so a server-side AOT tool or
  harness built on `MockTransport` now throws too.
- `kyc.sendMockEvent` and `deposits.sendMockEvent` throw `StateError`
  unless the client targets `mock` or `testnet`, or runs on a
  `MockTransport`.
- `MockTransport` answers `409 idempotency_key_reused` for a reused key with
  a different request, and `403 user_mismatch` when a request names a user
  other than the caller (`X-Puente-User-Id` or `actingUserId`). New opt-in
  `strictOwnership` also refuses an unidentified caller (`400
  user_required`).
- `toString()` of models holding personal data, of `PuenteConfig` and of
  `WebhookVerifier` no longer prints names, contacts, CLABEs, addresses,
  free text, keys or secrets.
- `packageVersion` (sent as `X-SDK-Version` and in `User-Agent`) is now
  `0.9.0`, matching `pubspec.yaml`.
- A `TransportException` from a throwing `tokenProvider` names only the
  error type; the provider's message (which can quote a token) is dropped.
- `InvalidArgumentException.toString()` no longer prints the rejected
  value; read `.value` when debugging.
- `Currency.fromCode` refuses non-ASCII input (`'uſd'` used to parse as
  USD through Unicode upper-casing).
- `WebhookVerifier` treats a whitespace-only secret like an empty one
  (`misconfigured`).
- Default idempotency keys always come from `Random.secure()`, even if
  another package swaps the uuid package's global generator.
- Dependencies: `equatable` is now `^3.0.0` (was `^2.0.5`). An app that
  pins equatable 2 must move to 3 to resolve. The minimum Dart SDK
  (`>=3.3.0`) is unchanged. Development only: `lints` `^6.1.0`, and CI runs
  Dart 3.14.3.

## 0.9.0 - 2026-10-12

**Fee-inclusive quotes.** `quotes.create(feeInclusive: true)` treats the
amount as the total cost: the server takes its fee out first and converts
the rest. It is for moving a whole balance, such as a wallet changing
currency, where there is nothing left over to pay a fee on top.

- On such a quote `totalCost` equals the amount asked for, `sourceAmount` is
  that total less `fee`, and `targetAmount` is what the remainder converts
  to. The wire invariant `total_cost = source + fee` still holds.
- `MockTransport` prices it from the same fixtures, with the fee capped at
  the total (an empty balance pays no fee).
- **Ahead of the backend.** The flag goes out as `fee_inclusive: true`, and
  the axum backend drops unknown fields, so today's server would answer with
  the fee on top. The SDK checks that `totalCost` equals the amount asked for
  and throws `DecodeException` (target `Quote.totalCost`) when it does not,
  rather than return a quote that means something else.

## 0.8.0 - 2026-10-12

**Brazilian reais in the mock.** `Currency.brl` (`"BRL"`, 2 decimals), so a
client can build and demo Brazil offline.

- `MockTransport` prices reais from fixtures anchored at 1 BRL = 3.45 MXN,
  with the dollar legs derived from that and the 19.73 peso rate:
  `BRL<->MXN`, `BRL<->USD` and `BRL<->USDC`. Same-currency BRL quotes are
  same-region P2P with no fee, like every other currency; cross-border ones
  charge the usual $1.00-USD-equivalent flat fee in the source currency.
- **Ahead of the backend.** `puente_core::Currency` has no reais yet, so the
  live backend rejects a BRL quote with a 422 until it does. Until then,
  BRL in a non-mock build is a validation error, not a price.

Minor version, not patch: a consumer with an exhaustive `switch` over
`Currency` stops compiling until it handles `brl`.

## 0.7.0 - 2026-09-06

**Didit verification handoff.** `KycSession` can now tell a client how to
launch verification, which it previously could not.

- `KycSession.verificationUrl` — the hosted verification page, present on the
  creation and resume responses only. Like `clientToken` it is excluded from
  `toJson()` and masked in `toString()`: both are live capabilities over one
  person's identity verification, and anyone holding the URL can submit their
  own document and selfie into that session. Always check the host before
  opening it.
- `KycVerificationSurface` (`hosted_url` | `native_sdk` | `none` | `unknown`)
  and `KycSession.verificationSurface`. Switch on this rather than on
  `provider` or on whether a string looks like a URL — presentation and vendor
  are different questions, one backend can serve both surfaces at once, and an
  unrecognised surface reports `launchable == false` rather than being guessed
  at.
- `KycSession.providerEnvironment` (`live` | `sandbox` | `mock`). Worth
  showing in the UI: for Didit the environment is a property of the API key's
  application rather than of any URL, and the vendor's management API does not
  report it, so a sandbox key in production is otherwise invisible.
- `provider` may now be `didit`.

All three fields are optional and tolerant of absence, so this build talks to
an older backend unchanged.

## 0.6.0 — 2026-08-27

**Full-audit hardening.** Security, correctness, and API-safety fixes from
an end-to-end audit of the SDK (architecture, API surface, error handling,
credential handling, financial-operation safety). No wire-contract changes:
the routes, request bodies, and response shapes are identical to 0.5.0.

### Security

- **Path identifiers can no longer retarget an authenticated request.**
  Dart's `Uri` resolves dot segments while assembling a path, so an
  identifier containing `..` silently redirected the request to a different
  endpoint *with the `Authorization` header still attached*.
  `clabe.lookup('../../v1/transfers')` issued an authenticated
  `GET /v1/transfers` — a value typed into a CLABE form field could redirect
  a lookup onto an unrelated endpoint — and
  `transfers.retrieve('../../../balances')` escaped the `/v1` prefix
  entirely. Every caller-supplied path identifier now passes through
  `ResourceBase.pathSegment`, which rejects separators, percent escapes,
  query/fragment delimiters, control characters, and dot segments before
  anything reaches the wire. Pre-encoded traversal (`%2e%2e`) is rejected
  too, since it normalizes back to `..`.
- **A cleartext `http://` base URL is refused** for any non-loopback host.
  `baseUrlOverride` exists for pointing at a local `puente-api`; nothing
  previously stopped it from carrying a production key to an arbitrary
  `http://` host, where the bearer token, the CLABE, the beneficiary name,
  and the raw SSN/ITIN/CURP submitted through `onboarding.updateProfile`
  would all travel in the clear. `http://127.0.0.1`, `http://localhost`,
  and every `https://` URL are unaffected.
- **Observers no longer receive key material.** The `Authorization` value
  is masked to `Bearer ***`; the previous masking emitted the last four
  characters of the secret into a sink that is commonly forwarded to Sentry
  or a log aggregator. `Idempotency-Key` keeps its head/tail masking — it
  is a correlator, not a credential.
- **Argument guards survive a release build.** The paired-field checks in
  `onboarding.updateProfile` were `assert`s, which Dart strips from release
  builds; in production a half-supplied pair was serialized as
  `{"type": "ssn", "value": null}` instead of failing locally. They are now
  runtime guards in every build mode.

### Correctness

- **An ambiguous outcome is now safely retryable.** `PuenteException` gains
  `idempotencyKey`, populated on every failure that carried one. A timeout
  on `transfers.create` does not mean the transfer did not happen; because
  the SDK mints the key internally, a caller previously had no way to retry
  except with a freshly minted key — which the server reads as a second,
  distinct transfer. Retry with `e.idempotencyKey` and the server replays
  the original outcome instead of executing again.
- **Side-effecting POSTs that lacked an idempotency key now send one.**
  The transport retries POSTs on 5xx and on transport errors, so
  `onboarding.submitConsents` (a consent record with legal weight) and
  `personalInfo.requestCorrection` (a reviewable ticket) could be applied
  twice by the SDK itself. `onboarding.updateProfile` and `accounts.update`
  gained keys as well, and all four accept an explicit `idempotencyKey`.
- **A decode failure is a `PuenteException`.** `PuenteException` is
  documented as the single catch-all for every SDK failure, but model
  constructors let raw `FormatException` / `TypeError` / `ArgumentError`
  escape on an unexpected wire shape — so a caller who wrote
  `on PuenteException` crashed on any backend wire change. Response
  decoding now runs through `ResourceBase.decode` / `decodeList` and
  surfaces the new `DecodeException`, which carries the target model, the
  originating `requestId`, and the underlying error as `cause`.
- **`StaleQuoteException` keeps its context.** A server-emitted
  `409 quote_expired` dropped `requestId` — on precisely the money-critical
  path where support correlation matters most. It now carries `requestId`
  and `idempotencyKey`, and reads timestamps from the ambient `clock`
  rather than `DateTime.now()`, matching the rest of the SDK and making
  `withClock` tests deterministic.

### API

- New `DecodeException` and `InvalidArgumentException`, both
  `PuenteException` subclasses, exported from
  `package:puente_railway/puente_railway.dart`.
- New `idempotencyKey` field on `PuenteException` and every subclass.
- `transfers.watch` and `deposits.watch` accept `throwOnTimeout`
  (default `false`, preserving existing behavior). By default a timed-out
  poll completes the stream normally, which is indistinguishable from
  settlement — a UI that renders `onDone` as success reports a
  still-in-flight transfer as finished. Opt in to receive a
  `TimeoutException` instead.
- New optional `idempotencyKey` parameters on `accounts.update`,
  `onboarding.updateProfile`, `onboarding.submitConsents`,
  `personalInfo.requestCorrection`, and `kyc.sendMockEvent`.

All additions are source-compatible with 0.5.0. The one behavior change a
caller can observe is that a malformed 2xx body now raises
`DecodeException` rather than a raw `FormatException`; code that caught
`PuenteException` gains coverage it did not have, and code that caught
`FormatException` explicitly should switch to `DecodeException` (the
original error remains available as `cause`).

## 0.5.0 — 2026-07-17

**External-wallet deposits client.** Typed surface for the Puente
deposits domain (`docs/deposits-external-wallet-design.md`,
`feature/external-wallet-deposits`): a user deposits a supported
stablecoin from their own wallet, Puente routes it (via a
provider-neutral meta-router) to native Circle USDC on Solana at a
user-specific deposit address, verifies settlement independently, and
credits the ledger exactly once. The SDK renders backend state and hands
signing requests to the external wallet — it is never the financial
source of truth: all amounts are integer minor units passed through
verbatim, and no fee/FX/slippage math exists client-side.

### New resources

- `client.deposits` (`DepositsResource`) — `getSupportedAssets` (the
  server-side source-asset allowlist), `createSession` (assigns the
  user's Solana deposit address), `retrieve`, `getQuote`
  (`POST …/quotes`; re-quote legal until prepared), `prepare` (returns a
  typed `PreparedDeposit` with the exact-amount approval + route
  transaction signing requests and the validated spender),
  `reportSubmission` (tx hash is a hint — the server verifies
  settlement independently), `events` (append-only transition audit),
  `list` (per-user, paged), `watch` (polling lifecycle stream with the
  `TransfersResource.watch` semantics — stops on terminal states,
  `compliance_hold` is emitted but non-terminal), and the dev-only
  `sendMockEvent` (drives the VENDOR_MODE=mock lifecycle; the route does
  not exist on live backends).
- Per-hop idempotency: every POST auto-generates a UUIDv4 key;
  `DepositsResource.deriveHopKey(key, 'quote')` derives stable
  `'$key:quote'`-style keys so one user gesture maps to replayable keys
  across the whole flow.
- Error mapping: server `409 quote_expired` surfaces as the existing
  `StaleQuoteException`; every other stable code (`unsupported_asset`,
  `deposits_disabled`, `capability_unavailable`, `deposit_not_found`,
  `quote_required`, `amount_below_minimum`, `amount_above_maximum`,
  `illegal_state`, …) rides `ApiException.code` untouched.

### New models

`SupportedDepositAsset`, `DepositSession` (full wire doc: quote
sub-object, destination fields, provider route id, signing handoff,
failure code/details, and the whole timestamp trail),
`DepositQuote` + `DepositFee` (integer minor-unit amounts; USD totals as
display-only decimal strings), `DepositDisplayEstimate` (regional
display block — FX is labeled `indicative`, no MXN liability exists
until an FX conversion actually executes), `DepositEvent`,
`PreparedDeposit`, and the unknown-tolerant `DepositStatus` enum
(`isSettled` / `isFailure` / `isTerminal`; sweep states are post-credit
internal and count as settled-terminal for `watch`). New Dart 3 sealed
union `PuenteSigningRequest` — `EvmTransactionSigningRequest`,
`EvmErc20ApprovalSigningRequest`, `SolanaTransactionSigningRequest`, and
the `UnknownSigningRequest` fallback (`fromJson` dispatches on `type`
and never throws on a new variant, so a new backend signing scheme can't
crash a deployed app; `switch` over the union stays compile-time
exhaustive). Malformed session payloads throw a typed `FormatException`
instead of a cast crash.

### Mock transport

`MockTransport` models the full deposit lifecycle with the design doc's
exact wire shapes and stable error codes (`deposit_not_found` 404,
`quote_expired` 409, `quote_required` 409, `illegal_state` 409,
`unsupported_asset` 400, `amount_below_minimum` / `amount_above_maximum`
400, `capability_unavailable` 503 for Solana-source,
`deposits_disabled` 503 via the new `depositsEnabled` toggle):
deterministic per-user deposit addresses, fixture route quotes
(documented as NOT production truth — $0.35 fixture fees netted with
integer math, 1% slippage floor, 2-minute TTL, labeled-indicative
display estimates), prepare with exact-amount approval + route
transaction payloads, and a `settlementLatency`-driven progression
`submitted → routing → destination_detected → credited` after
`reportSubmission` (synchronous at `Duration.zero`). Exceptional paths
move only via `POST /deposit-sessions/:id/mock-events` (`quote`,
`prepared`, `submitted`, `routing`, `settle`, `settle_finalized`,
`underpay`, `wrong_asset`, `route_failed`, `compliance_hold`,
`compliance_release`, `credit`, `sweep`, `quote_expired`) — the mock
never fails or settles on its own beyond the happy-path timers.
Idempotency replay covers all the new POSTs.

### Housekeeping

- `packageVersion` const synced with pubspec at `0.5.0`.
- 49 new tests (model round-trips incl. unknown-enum and sealed-union
  dispatch, resource flow, mock contract pins, integration demo flow);
  suite now 200.

### Companion Puente changes

`feature/external-wallet-deposits`: `crates/puente-deposits` (domain
state machine, `DepositRouteProvider` trait with Trustware live adapter
+ deterministic mock, per-user deposit addresses, RPC settlement
verification, atomic ledger credit, treasury sweep, reconciliation),
migration `0013_external_wallet_deposits.sql`, `/v1/deposit-*` routes in
`puente-api`, and worker loop functions. See
`docs/deposits-external-wallet-design.md` +
`docs/deposits-trustware-capabilities.md`.

## 0.4.0 — 2026-07-07

**Onboarding / KYC / Personal Information client.** Typed surface for the
Puente end-user KYC domain (backend migration 0012 + `kyc::router`,
`feature/puente-kyc-incode-scaffold`). The backend stays the sole KYC
authority — nothing in this SDK can set `kyc_status`/`kyc_tier`; clients
submit data and render backend state.

### New resources

- `client.onboarding` (`OnboardingResource`) — `createApplicant`
  (merchant-credential bootstrap; returns the one-time `pat_…` applicant
  bearer token), `getPolicy` (region-aware policy: allowed documents,
  identifier requirements incl. the US SSN/ITIN one-of group, versioned
  disclosures, manual-review flags, `requires_legal_review`/`mock_only`
  labels), `getProfile`, `updateProfile` (server-validated partial
  update), `submitConsents` (versioned; stale versions 409).
- `client.kyc` (`KycResource`) — `createSession` (duplicate-safe: an
  in-flight session is returned with `duplicate=true`), `currentSession`,
  `walletReadiness` (the ONLY wallet gate), and the dev-only
  `sendMockEvent` (drives the VENDOR_MODE=mock lifecycle; the route does
  not exist on live backends).
- `client.personalInfo` (`PersonalInfoResource`) — masked, region-aware
  Personal Information view + review-routed `requestCorrection`.

### New models

`ApplicantCredentials`, `RegionPolicy` (+`PolicyDocumentOption`,
`PolicyIdentifierRequirement`, `PolicyDisclosure`, `PolicyChoiceOption`,
`LegalReviewStatus`, `IdentifierRequirementLevel`), `OnboardingProfile`
(+`MaskedIdentifier`, `IdentityDocumentChoice`, `OnboardingAddress`,
`OnboardingConsent`), `KycSession`, `MockKycEventResult`,
`WalletReadiness`, `PersonalInfo` (+`VerificationSummary`),
`CorrectionRequestReceipt`, `KycStatus`, `VerificationSessionStatus`.
All status enums are unknown-tolerant (`.unknown` fallback) so an old app
never crashes on a new backend value.

### Security posture

- Applicant/session tokens are excluded from `toJson()` and masked in
  `toString()` — credentials never round-trip through caches or logs.
- Sensitive identifiers (SSN/ITIN/CURP) surface as type+last4
  `MaskedIdentifier` only; the raw value is submitted once and hashed
  server-side.
- Applicant-scoped auth rides the existing `PuenteConfig.tokenProvider`
  mechanism (no `sk_` keys in mobile code).

### Mock transport

`MockTransport` models the whole onboarding/KYC surface with the exact
backend wire shapes and error codes (`underage`, `identifier_not_allowed`,
`document_not_supported`, `stale_disclosure_version`, `profile_incomplete`,
`consent_required`, `terminal_state`, `already_approved`,
`profile_locked`, `no_session`, …), single-active-session semantics, the
mock-events state machine, and policy-flagged paths that route to manual
review even on provider approval. Deterministic; the mock never
self-approves.

### Housekeeping

- `packageVersion` const (was stale at `0.3.0`) synced with pubspec at
  `0.4.0`.
- 45 new tests (196 assertions across the KYC flow); suite now 151 tests.

### Companion Puente changes

`feature/puente-kyc-incode-scaffold`: migration `0012_kyc_onboarding.sql`,
`kyc::{router,policy,provider}`, applicant `pat_…` bearer auth in
`auth_middleware`, Incode Omni provider scaffold behind `VENDOR_MODE`.

## 0.3.1 — 2026-07-06

**Mock fee fixture: USD-anchored.** `MockTransport`'s cross-border flat
fee was `100` minor units of *whatever the source currency was*, so an
MXN-source quote (the region-change corridor) charged $1.00 MXN
(~US$0.05) instead of the backend's $1.00 USD default policy. The fixture
is now anchored to $1.00 USD and charged in the source currency at the
fixture rate: USD source → 100, MXN source → 1 973 (=$19.73 MXN), USDC
source → 1 000 000 (6-decimal minor units). Wire shape is unchanged —
fees stay denominated in the source currency per the backend contract.

- `crossBorderFlatFeeFixtureMinor` renamed to
  `crossBorderFlatFeeUsdFixtureMinor` (dev-only mock surface).
- New contract tests pin the MXN- and USDC-source fee equivalents.

## 0.3.0 — 2026-07-05

**Treasury & Profit Management alignment.** The SDK is now a pure typed
client of the Puente Rust backend: it never calculates fees, FX, totals,
or margins — it deserializes what the backend decided and exposes it
safely.

### New treasury models
- `FeeBreakdown` — itemized backend fees (`flat_fee_minor`,
  `fx_spread_fee_minor`, `vendor_fee_minor`, `total_fee_minor`,
  `currency`) as tagged `Money` values. Decode-only; the total is taken
  verbatim from the wire, never summed locally.
- `VendorCostBreakdown` — per-vendor settlement costs on receipts
  (`etherfuse_minor`, `network_minor`, `other_minor`). Decode-only.
- `TransferReceipt` + `ReceiptMetadata` — the settlement receipt from
  `GET /v1/transfers/{id}/receipt`, including the cNFT proof block
  (`folio`, `asset_id`, `metadata_uri`, `mint_signature`).
- `TransferIntent` — the typed `POST /v1/transfers` request body. The
  intent is the only thing a client submits; amounts and fees always
  come from the referenced backend quote.
- `CurrencyLeg` enum (`USDC` / `OUSD` / `CETES`, unknown-tolerant) and a
  new `Currency.ousd` value.

### Real-backend quote contract
- `Quote.fromJson` now also accepts the current backend shape
  (`quote_id`, `source_amount_minor` / `destination_amount_minor`,
  `fx_rate` decimal string, `total_fee_minor`, `total_cost_minor`,
  `transfer_type`, `currency_leg`, `fee_breakdown`) alongside the legacy
  shape. New optional fields: `Quote.feeBreakdown`, `Quote.currencyLeg`,
  `Quote.transferType`, `Quote.totalCost`. `exchangeRate` is documented
  display-only (parsed from the wire string).
- `Transfer` gains optional `feeBreakdown`, `quoteId`, and
  `transferType`, parsed when the server sends them.
- `QuotesResource.create` sends both the legacy body keys and the
  current backend keys (`source_amount_minor`, `destination_currency`)
  in one JSON object, plus an optional `beneficiaryCountry` parameter.

### Receipt endpoint + intents
- `TransfersResource.receipt(id)` — `GET /v1/transfers/{id}/receipt`,
  returns a `TransferReceipt` (409 `receipt_unavailable: …` until the
  transfer settles).
- `TransfersResource.createFromIntent(intent)` — execute a
  `TransferIntent` directly. `create` gains optional `senderUserId` /
  `receiverUserId` for P2P transfers.

### Mock stripped of financial computation
- `MockTransport` no longer computes fees or FX (the 50 bps fee math and
  net-of-fee conversion are gone). It now serves clearly documented
  **dev fixtures** mirroring backend defaults: same-currency quotes have
  a **zero** fee and `fx_rate "1"`; cross-currency quotes use a flat
  100-minor-unit fee fixture and a fixed fixture rate table. Real
  numbers ALWAYS come from the backend quote.
- Mock quotes are stored in-memory; mock transfers resolve the
  referenced quote and use its amounts **verbatim** — unknown
  `quote_id` → 404 `quote_not_found`, expired → 409 `quote_expired`.
- Mock now emits the full real-backend quote response shape alongside
  the legacy keys, and serves `GET /transfers/{id}/receipt` with a
  deterministic cNFT fixture.
- `PuenteClient` now **throws `StateError`** when
  `PuenteEnvironment.mock` is used in a release build
  (`dart.vm.product`).

### BREAKING: import moves
- `MockTransport` moved out of the main barrel to
  `package:puente_railway/testing.dart` (dev-only fixture adapter).
  `PuenteClient.mock()` keeps working unchanged.
- `WebhookVerifier` moved out of the main barrel to
  `package:puente_railway/server.dart` — webhook HMAC secrets must
  NEVER ship in a mobile app.

### Mobile-safe auth
- New `PuenteConfig.tokenProvider` (`Future<String> Function()`): when
  set, `HttpTransport` resolves the `Authorization` bearer fresh on
  every request attempt from your backend-minted short-lived session
  token. `apiKey` is now optional; `sk_` merchant keys are documented
  SERVER-SIDE ONLY. Config throws `ArgumentError` when neither source is
  provided (non-mock); `tokenProvider` wins when both are set.

### Housekeeping
- Dropped unused `json_annotation` / `json_serializable` /
  `build_runner` dependencies (models are hand-written; no `.g.dart`
  files exist).
- New GitHub Actions CI: format check, `dart analyze --fatal-infos`,
  `dart test` on pushes to `main` and PRs.

## 0.2.0 — 2026-06-11

**Production-grade rewrite.** Breaking API changes; existing 0.1.x
callers will need to update.

### Architecture
- New layered design: `PuenteClient` → `PuenteTransport` (abstract)
  → resources / models. Transport options are `HttpTransport` (real),
  `MockTransport` (in-memory, deterministic), and a swap-in slot for
  custom transports (golden tests, record/replay).
- New `PuenteRemittance` high-level facade for the
  `quote → transfer → watch` flow Pesito's demo uses.
- New `PuenteEnvironment` values: `mock`, `testnet`, `sandbox`,
  `production`. `PuenteClient.mock()` works fully offline.

### Money + currency
- `Currency` is now an `enum` with `decimals` and ISO-style `code`,
  mirroring `puente_core::Currency` in the Rust workspace.
- `Money` now uses `minorUnits` + `Currency` (was `cents` + `String`).
  Currency mismatch on arithmetic throws `StateError`. New
  `Money.fromMinor`, `Money.major`, `Money.fromDecimal` constructors;
  the decimal parser uses integer math (no floating-point loss).

### Webhooks
- `WebhookVerifier` now accepts **both** signature formats Puente
  emits: Stripe-style `t=…,v1=…` (product-shaped outbound) and raw
  hex `X-Signature` (Etherfuse-shaped inbound).
- **Security fix:** HMAC compare is now constant-time on the decoded
  byte arrays (was `!=` on hex strings — timing-attackable). Closes
  proposed issue `sdk-02-webhook-compare-timing`.
- Inject a `Clock` via `package:clock` for deterministic tests. The
  test suite uses `withClock(Clock.fixed(...))` so timestamp checks no
  longer flake.
- `WebhookException` now carries a typed `WebhookFailureReason` so
  callers can branch on `malformedHeader` / `staleTimestamp` /
  `signatureMismatch` / `invalidJson` / `misconfigured`.

### Resources + idempotency
- Every money-moving resource method (`quotes.create`,
  `transfers.create`, `transfers.cancel`, `accounts.create`) accepts
  an optional `idempotencyKey`. The SDK auto-generates a UUIDv4 when
  the caller doesn't supply one. Header is `Idempotency-Key`. Closes
  proposed issue `sdk-03-idempotency-key-support`.
- `transfers.watch(id)` streams lifecycle updates as a
  `Stream<Transfer>` until a terminal state — polling logic moves out
  of UI code.

### Errors
- `TransportException` is a new typed exception for "request never
  reached the server" (timeout, DNS, TLS). Distinct from
  `ApiException` (which is "server answered, status was bad"). UX can
  finally tell those two cases apart.
- `RetryInterceptor`'s silent exception swallow is gone; the new
  `HttpTransport` reports every retry attempt to a `PuenteObserver`
  and surfaces a `TransportException` after the retry budget is
  exhausted.

### Observability
- New `PuenteObserver` hook for `onRequest` / `onResponse` /
  `onRetry` / `onError`. Defaults to silent; pass a subclass to wire
  Sentry / OpenTelemetry / print logging.
- `Authorization` and `Idempotency-Key` are masked in observer events.

### Metadata fixes
- `pubspec.yaml` `homepage` / `repository` / `issue_tracker` now point
  at `github.com/Aztlan-Software/puente-flutter-sdk`. Closes proposed
  `sdk-04-pubspec-metadata-fix`.
- Dropped `flutter_test` for unit tests; the SDK now uses
  `package:test` so the core works in pure Dart (server, CLI). Flutter
  widget tests can still consume the package — they just go in the
  example app, not the SDK itself.
- Dropped the `json_serializable` build step. Models are hand-written
  with explicit `fromJson`/`toJson` — fewer moving parts at install
  time, generated `.g.dart` files no longer churn in PRs.

### Tests
- 62 unit + integration tests, all passing under `dart test`.
- Webhook verifier suite covers Stripe-style, raw-hex, tampered
  payloads, stale timestamps, malformed headers, constant-time
  compare, misconfiguration, and the `sdk-02` timing-attack regression.
- New `test/integration/demo_flow_test.dart` end-to-end test that
  walks the exact "CLABE lookup → quote → transfer → watch lifecycle
  → idempotent retry" flow Pesito's testnet demo will run.

### Companion Puente changes
- `Aztlan-Software/Puente` adds opt-in in-memory `/v1/{quotes,transfers,
  accounts,clabe}` routes behind `PUENTE_ENABLE_DEMO_ROUTES=1`. Lets
  the SDK's `HttpTransport` integration-test against a real
  `puente-api` binary while the production routes are still being
  built (Puente issues #9, #10, #11).

### Breaking changes summary
- `Money({cents, currency: String})` → `Money.fromMinor(int, Currency)`.
- `PuenteClient(apiKey: …, environment: …)` →
  `PuenteClient(config: PuenteConfig(...))`. A `PuenteClient.mock()`
  helper covers the common no-config case.
- `QuotesResource.create(sourceAmount, sourceCurrency, targetCurrency)`
  → `QuotesResource.create(sourceAmount, targetCurrency)`. The source
  currency now comes from `sourceAmount.currency` — eliminates the
  duplicate-source-currency footgun.

## 0.1.0

- Initial release
- QuotesResource: create
- TransfersResource: create, retrieve, list, cancel
- AccountsResource: create, retrieve, update
- ClabeResource: lookup
- WebhookVerifier with HMAC-SHA256
- Sandbox + production environments
- Exponential backoff retry
