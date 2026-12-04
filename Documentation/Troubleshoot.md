# Troubleshooting

Log tags are explained in [NotifierLog.md](NotifierLog.md). Start with `sudo sh checkHealth.sh`.

## Push refused: `BadDeviceToken`

```
PUSH-FAIL  APNs 400 for d0a9ed71… (sandbox, mail): {"reason":"BadDeviceToken"}
```

**Cause.** A token works only on the APNs environment its build was signed for, whichever app it is: TestFlight and App Store → production, Xcode (`make deployDev`) → sandbox. A TestFlight copy of `app.analog.dev` holds a production token; a release app installed from Xcode holds a sandbox one. Until 2026-12-04 the notifier picked the environment from the app, so such phones were refused on every push.

**Now.** A new token starts from its app's usual environment; on `BadDeviceToken` the push goes straight to the other one, and the one that accepts is saved. Once per new token this is expected:
```
PUSH-FAIL    APNs 400 for d0a9ed71… (sandbox, mail): {"reason":"BadDeviceToken"}
PUSH         APNs ping sent for d0a9ed71… (production, mail)
ENV-LEARNED  push environment for d0a9ed71… is production (learned from APNs)
```
Later pushes show only `PUSH`; `sudo ./listTokens.sh d0a9ed71` shows the saved environment.

**Still refused.**
- No retry after the `PUSH-FAIL`: either the server runs an older notifier (fetch the current `install.sh`, `sudo sh install.sh --fix`) or the other environment has no key (`checkHealth.sh`: `[apns.<env>] not configured`; install it with `--install-key`).
- Refused on both: the token itself is invalid. The registration is kept; opening the app registers its current token again.
