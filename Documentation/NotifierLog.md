# notifierLog.sh tags

`notifierLog.sh` tags each analog-notifier log line. Addresses appear as their first 8 hex characters; filter by that prefix. `--only <group>` keeps one group.

| Tag | Group | Meaning |
|---|---|---|
| `REGISTER` | register | A phone bound its push token to its address; apps do this on every launch. `(sandbox)` / `(production)` is the environment it will be pushed through. `changed=False`: nothing new. `changed=True`: new token, app or identity. |
| `UNREGISTER` | register | A phone removed its registration (sign-out, or notifications switched off). |
| `REJECT` | problems | A registration was refused (bad token or unknown app). |
| `PUSH` | push | Apple accepted a push (`200`). "Trailing ping" is the push sent when a coalescing window closes. Doesn't prove the phone acted on it. |
| `PUSH-FAIL` | problems | Apple refused a push (status and reason on the line), or the request didn't get through. |
| `ENV-LEARNED` | push | After `BadDeviceToken`, the other environment accepted the push; it's now saved for that phone. |
| `COALESCE` | push | Another message for the same phone within 60 s of its last push: no push now, one trailing ping when the window closes, so the last message still wakes the phone. |
| `RELAY` | push | Mail for a phone is still unfetched and its next hop is a registered phone: that neighbour gets a silent push so rnsd can forward through it. |
| `RELAY-FAIL` | problems | The relay check couldn't run (e.g. rnsd's path table unreadable). |
| `NO-TOKEN` | problems | 5-minute count of stored messages for addresses with no registration; those phones can't be pushed. Normal on a propagation node: peer syncs and non-Analog users count too. |
| `ENV-MISMATCH` | problems | A phone is bound to an environment with no key on this server; skipped. |
| `ANNOUNCE` | announce | The notifier announces its registration address (every 5 min) so apps can find it. |
| `START` | announce | Startup: identity, listener up, link to rnsd's path table, relay wake on/off. |
| `OTHER` | other | systemd lines and anything untagged, e.g. "dropped token for…": a token Apple reported dead (`410`) was removed. |

## Typical sequences

A token from the other environment, learned on its first push; later pushes go straight there:
```
PUSH-FAIL    APNs 400 for 3f2a9c1e… (production, mail): {"reason":"BadDeviceToken"}
PUSH         APNs ping sent for 3f2a9c1e… (sandbox, mail)
ENV-LEARNED  push environment for 3f2a9c1e… is sandbox (learned from APNs)
```

A burst of messages, coalesced:
```
PUSH         APNs ping sent for 3f2a9c1e… (production, mail)
COALESCE     coalesced (within window) for 3f2a9c1e… — trailing ping armed
PUSH         trailing ping for 3f2a9c1e… (window closed)
PUSH         APNs ping sent for 3f2a9c1e… (production, mail)
```
