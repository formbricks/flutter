# formbricks

First-party Flutter SDK for [Formbricks](https://formbricks.com). Connect your
Flutter app to a Formbricks workspace, identify users, set attributes, track
code actions, and render targeted in-app surveys in a `WebView` overlay.

Targets **iOS and Android**.

## Install

```bash
flutter pub add formbricks
```

```dart
import 'package:formbricks/formbricks.dart';
```

## Quick start

Mount the `Formbricks` widget once, high in your tree (e.g. wrapping or
alongside your app's home). It initializes the SDK on mount and renders any
triggered survey in a modal overlay:

```dart
import 'package:flutter/material.dart';
import 'package:formbricks/formbricks.dart';

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Stack(
        children: [
          const HomePage(),
          // Initializes the SDK and hosts the survey overlay.
          Formbricks(
            appUrl: 'https://app.formbricks.com',
            workspaceId: 'wsp_...',
          ),
        ],
      ),
    );
  }
}
```

Then drive the SDK through its static API from anywhere:

```dart
// Trigger a code action — shows a matching, eligible survey.
await Formbricks.track('button_clicked');

// Identify the current user and set attributes.
await Formbricks.setUserId('user_123');
await Formbricks.setAttribute('plan', 'pro');
await Formbricks.setAttributes({'plan': 'pro', 'mrr': 99, 'signup_date': DateTime.now()});

// Pick a survey language, then clear identity on sign-out.
await Formbricks.setLanguage('de');
await Formbricks.logout();
```

All static methods run in submission order (a `setUserId` followed by
`setAttribute` can't race). Each returns a `Future<Result<void, FormbricksError>>`.

The widget runs the SDK: while it is mounted, the SDK's shared targeting code
(SDK Core) runs in a 0×0 WebView inside it. A call made while it isn't
mounted, `Formbricks.setup(...)` included, returns at once and runs when it
mounts, so awaiting calls before `runApp` still works; a failure of such a
call is logged. Unmounting the widget stops SDK Core; mounting it again picks
up the saved user state and survey history.

## Public API

| Method                                              | Description                                                              |
| --------------------------------------------------- | ------------------------------------------------------------------------ |
| `Formbricks(appUrl:, workspaceId:, logLevel:)`      | Host widget — initializes the SDK and renders triggered surveys.         |
| `Formbricks.setup({appUrl, workspaceId, logLevel})` | Imperative initialization. Idempotent.                                   |
| `Formbricks.track(String name)`                     | Fire a code action; shows a matching eligible survey.                    |
| `Formbricks.setUserId(String userId)`               | Identify the contact. Switching ids resets the prior user's state first. |
| `Formbricks.setAttribute(String key, Object value)` | Set one attribute (`String` / `num` / `DateTime`).                       |
| `Formbricks.setAttributes(Map<String, Object>)`     | Set several attributes at once.                                          |
| `Formbricks.setLanguage(String language)`           | Set the survey language.                                                 |
| `Formbricks.setAppearance(FormbricksAppearance)`    | Surveys render `light` (default), `dark`, or `system`. See Dark mode.    |
| `Formbricks.logout()`                               | Reset to an anonymous session.                                           |

`setUserId('')` (or a whitespace-only id) returns an error and changes nothing,
so an identified user stays identified. Call `logout()` to clear the user.

Attribute keys must be lowercase letters, numbers, and underscores, and start
with a letter. `DateTime` values are sent as UTC ISO-8601 strings; numbers stay
numbers. Identity/attribute changes are debounced (~500 ms) and coalesced into a
single backend request.

## Dark mode

Surveys render light by default:

```dart
Formbricks.setAppearance(FormbricksAppearance.dark); // light, dark or system
```

- Works before or after `setup`, or pass `appearance:` to the `Formbricks` widget. A string (`'dark'`) is accepted too.
- An open survey switches in place; the typed answer and current question stay.
- `system` follows **your app's** theme (its `Theme` / `ThemeMode`, else the Cupertino theme), not the phone's, and updates live.
- Kept across `logout()`, forgotten on app restart, never sent to the server. An unknown value is logged and falls back to light.
- Needs a Formbricks server that supports dark mode; an older server keeps surveys light.

Custom CSS configured in Formbricks needs no SDK call; it arrives with the workspace state.

## Identification & targeting

- **Anonymous** sessions can be shown any survey that isn't gated behind a
  targeting segment.
- After `setUserId`, the backend returns the user's matched **segments**;
  segment-targeted surveys are shown only to users in a matching segment.
- `setLanguage` **without** a userId set updates only the local config (no
  network request) — it takes effect on the next survey shown.

A tracked action only shows a survey that passes eligibility:

- **`displayOption`** — `respondMultiple`, `displayOnce`, `displayMultiple`,
  `displaySome` (+ `displayLimit`).
- **`recontactDays`** — per-survey value, falling back to the workspace setting,
  measured from the last display.
- **`displayPercentage`** — a per-trigger dice-roll.

The SDK tracks displays and responses locally as they happen, so e.g. a
`displayOnce` survey stops triggering immediately after it has been shown.

## Initialization & error handling

`Formbricks.setup` reports problems through **three** channels:

```dart
try {
  final result = await Formbricks.setup(
    appUrl: 'https://app.formbricks.com',
    workspaceId: 'wsp_...',
  );

  switch (result) {
    case Ok():
    // SDK is ready.
    case Err(:final error):
    // Invalid input — error.message explains.
  }
} on FormbricksSetupError {
  // First-setup network/auth failure — the SDK enters a 10-minute cooldown.
}
```

- **Returns `Err`** for invalid input (missing or non-`http(s)` `appUrl` /
  `workspaceId`).
- **Throws `FormbricksSetupError`** when the _first_ setup attempt fails on the
  network/auth. The SDK then enters a 10-minute error cooldown, during which
  `setup` completes without trying again and no survey shows.
- Called before the `Formbricks` widget mounts, `setup` returns `Ok` once its
  input is valid, and these failures go to the log instead.

`setup` is idempotent (a second successful call is a no-op), and the SDK
refreshes the workspace and user state when they expire.

If SDK Core can't start in the WebView within 10 seconds, the SDK logs one
error, no survey shows, and calls end with `NotSetupError` until the next
`setup` tries again. Your app keeps running.

Set `logLevel: LogLevel.debug` to see the SDK's `🧱 Formbricks - …` trace,
which starts with the SDK Core version it runs; the default level is `error`. Logs never contain attribute values or other PII.

### How the SDK updates its targeting code

On start the SDK reads `<appUrl>/js/sdk/mobile.json` from your Formbricks
server, downloads the SDK Core copy it names, checks its SHA-256 and keeps it
in the SDK's own folder inside your app's sandbox. A targeting fix on the
server reaches your app without an app release. If the download fails, fails
its check, or the copy doesn't start, the copy bundled inside the SDK runs
instead, so an offline first start or an older server still works. Nothing is
downloaded from anywhere but your `appUrl`.

## Storage & privacy

Config is persisted with `shared_preferences` under the key `formbricks-flutter`.
This is **not encrypted at rest** — avoid putting sensitive Personally
Identifiable Information (PII) in attribute values. Survey responses are
submitted by the embedded WebView directly to your `appUrl` over HTTPS; the
Dart layer never handles response content.

## Platform support

iOS + Android only; Flutter Web and desktop are not supported. Surveys render by
loading `{appUrl}/js/surveys.umd.cjs` in a WebView, so that URL must be reachable
from the device. Formbricks Cloud and standard self-hosted instances serve this
script automatically — no extra setup is needed unless you host behind a
restricted network.
