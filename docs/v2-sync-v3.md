# V2 to V3 sync (QiscusCore iOS)

V3 (`support-carthage-v3`) forked from V2 (`master`) at `828be42` (2020-07-14). V2 fixes were
ported by hand with other hashes, so every V2 commit since the fork was checked against the V3
**code** (not commit messages) on `origin/support-carthage-v3`, then ported in this PR when it
was missing. V3 specific design is kept: several `QiscusCore` instances (one per app id), no
statics, `QMessage` / `QChatRoom` / `QAccount` models.

114 V2 commits: 34 already present, 44 ported in this PR,
5 not relevant, 31 version / README / docs only (listed at the end).

| V2 commit | Summary | V3 status | Notes |
|---|---|---|---|
| `256cb34` 2026-12-03 | fix(realtime): guard the /config realtime fields and server config with a lock | Ported in this PR (07bd238) | Realtime config fields behind a lock per QiscusCore instance. The ConfigManager.server lock is not needed: V3 keeps the server in UserDefaults (thread safe), read per access. |
| `b3a216d` 2026-12-03 | build(deps): pin the Xcode project to QiscusRealtime 1.10.0 | Ported in this PR (61e4e52) | Xcode project uses the Carthage QiscusRealtime 1.10.0 xcframework, deployment target 13.0. |
| `4e15b1e` 2026-12-03 | build(deps): use the released QiscusRealtime 1.10.0 | Ported in this PR (61e4e52) | QiscusRealtime 1.10.0 (podspec, Package.swift/.resolved, Cartfile/.resolved, Podfile). |
| `6097ab4` 2026-12-02 | Add Phoenix realtime transport selection (mqtt / both / phoenix) | Ported in this PR (07bd238) | Phoenix transport selection, adapted to the per-QiscusCore instance design. |
| `e1a8e74` 2026-04-09 | fix race condition on DownloadService.activeDownloads | Ported in this PR (9a8c939) |  |
| `85faed0` 2026-04-08 | fix CocoaMQTT dictionary race in didReceive suback and bump up version 1.14.17 | Ported in this PR (807f501) | Needed 0f9d7ed first: V3 built a new RealtimeManager on every access. |
| `3b9870b` 2026-04-08 | fix race condition pendingSubscribeTopic and bump up version 1.14.17 | Ported in this PR (aa63d49) |  |
| `07b2f5a` 2026-03-17 | prevent crash different thread when save local db | Ported in this PR (5da701d) | Merge observer limited to the container of the same QiscusCore (several cores in one process). |
| `d092e60` 2026-03-10 | implementation auth mqtt and bump up version 1.14.15 | Already present | `/mqtt_config`, `defaultUserMqtt/PassMqtt` per instance (QiscusCore.swift, RealtimeManager connect). |
| `edf2835` 2026-02-24 | fix race condition when save to db and bump up version 1.14.14 | Ported in this PR (67f4617) |  |
| `d6f8c41` 2026-01-27 | add code for security mqtt and bugfix crash | Already present | MQTTModel, getMqtt, connect(usernameSDK:...) and the network logger are in V3. The ConfigManager user cache race does not apply: V3 has no user cache (loads from UserDefaults). |
| `3ef6e17` 2025-10-23 | fix race condition crash and bump up version 1.14.12 | Ported in this PR (5021bac) | Part of the refresh token Router, rewritten as QiscusRequestCoordinator. |
| `f0b67e5` 2025-10-22 | update using swiftyjson to parsing error | Ported in this PR (5021bac) | Router error parsing with SwiftyJSON (NetworkManager.errorMessage). |
| `5a5aa67` 2025-10-22 | fix error release cocoapods | Ported in this PR (5021bac) | Release build fix of the V2 Router, folded into the new Router. |
| `9c76b21` 2025-10-22 | fix can't release | Ported in this PR (5021bac) | Release build fix of the V2 Router, folded into the new Router. |
| `ad06000` 2025-10-22 | improve auto retry after token is expired and call refresh token | Ported in this PR (5021bac) | Router level 401/403 queue + single refresh + retry, per QiscusCore. |
| `21d784c` 2025-10-09 | fix completion retry send message when get expired token | Ported in this PR (5021bac) | Pending messages are resent after the refresh (fire and forget, no completion that can hang). |
| `f322dda` 2025-10-01 | improve refresh token flow for handle issue race condition 401 and bump up version 1.14.8 | Ported in this PR (5021bac) | maxErrorCountInvalidToken per instance, reset on login / refresh / logout. |
| `5910d70` 2025-09-25 | prevent crash when save - delete db and bump up version 1.14.7 | Ported in this PR (a56c2c4) |  |
| `792e712` 2025-09-12 | fix refresh token error 401 | Ported in this PR (5021bac) | "refresh token invalid" retried, /sync after refresh, 403 expired keeps the message pending. |
| `3703f7e` 2025-08-25 | fix issue refresh token and update unreadCount using int64 | Ported in this PR (5021bac, 15524d2) | Token topics unsubscribe/resubscribe (5021bac). unreadCount: clamped to Int16 instead of the Int64 Core Data model change (an attribute type change needs a new model version + migration; not done), getPayloadCustom ported (15524d2). |
| `99ec11b` 2025-07-15 | missed commit when call api getRoomsInfo | Ported in this PR (1cb75d2) |  |
| `39eeb52` 2025-07-15 | fix crash db when call api getRoomsInfo | Ported in this PR (1cb75d2) |  |
| `637c281` 2025-07-09 | fix crash comment.find(status:) and bump up version 1.14.2 | Ported in this PR (6727975) | Pending messages sorted by timestamp (DB fetch order is not guaranteed). |
| `a9e54f4` 2025-07-03 | - fix crash clearAllComment - fix crash when call getRoomInfo - bump up version 1.14.1 | Ported in this PR (1cb75d2) |  |
| `7f4bd15` 2025-06-17 | bump up version 1.14.0 and add feature new typing room | Ported in this PR (c99407f) | Delegate and handler were in V3, the typingAI topic subscribe was missing. |
| `289b7ca` 2025-05-20 | bugfix crash | Ported in this PR (dcbb749, ecb1742) | The worker part was already in V3. |
| `9933d1d` 2024-12-17 | fixing crash and implementation period for clear local db SDK, by default 7 days | Ported in this PR (5db16a5, f7d6f31) | Periodic local db clear per instance, done synchronously before loadData(). The QiscusThread change is not ported (see d0bf236). |
| `d0bf236` 2024-11-21 | add log and improve reconnect realtime using period time | Ported in this PR (05dadd2) | Bounded reconnect backoff per instance. Not ported: moving loadData() into QiscusThread.background (V3 storages rely on QiscusThread.background running synchronously). |
| `d5161a2` 2024-11-15 | add import UIKit for Swift Package Manager | Already present | `import UIKit` in QiscusCore.swift. |
| `859bdca` 2024-11-06 | update param deviceId when registerDeviceToken | Ported in this PR (ac3c265) |  |
| `69c2cf4` 2024-10-30 | fix issue status bubble message failed and pending changed to read after receiving new message | Ported in this PR (c0583ed) | Pending/failed messages are not marked read; sendPendingMessage syncs first. |
| `2fa8d32` 2024-09-18 | add delegate when success refresh token and fix bug crash | Ported in this PR (5021bac) | `isSuccessAutoRefreshToken` event. The worker `global.async` change was reverted in V2 by 289b7ca. |
| `6b33c02` 2024-08-13 | implement eventDelegate and bump up version 1.13.1 | Ported in this PR (6056b26) | eventdelegate stored on the QiscusCore instance. |
| `9931894` 2024-07-02 | add bundleId when registerDeviceToken | Ported in this PR (ac3c265) |  |
| `5c86ce0` 2024-04-30 | update flow refresh token | Ported in this PR (5021bac) | Refresh failure with 403 "unauthorized" sends `.isUnauthorized`. |
| `f97912b` 2024-04-02 | update privacy info and improve mechanism update comments from some case | Already present | QMessageStorage add() also matches by id, PrivacyInfo.xcprivacy at the repo root. |
| `436eb1c` 2023-11-17 | fix issues token after call API profile in the flow refresh token | Ported in this PR (5021bac) | QAccount(withoutToken:current:) for my_profile / update profile. |
| `ce05075` 2023-11-13 | fix issues looping when failing to send a message | Ported in this PR (c0583ed + review fixes) | Classified by HTTP status before parsing the body: 4xx (validation, ...) fail; no answer, 5xx, 408, 429 and an expired token stay pending and are resent (like V2). A sent message is never downgraded. |
| `05d9053` 2023-08-11 | add param publishEvent in func getAllRoom() & getAllChatRooms() | Ported in this PR (8eef2b2) |  |
| `5ce8358` 2023-07-27 | add config enable refresh token feature | Ported in this PR (5021bac) | enable_refresh_token (default false) per instance. |
| `566c91d` 2023-07-25 | clear local storage before calling api login if was login but not call api logout | Ported in this PR (3059a85) | Local cleanup (stopQiscusCore) before getNonce/getJWTNonce/loginOrRegister/setUser. |
| `4c1fa2b` 2023-04-25 | make to public var | Already present | QChatRoom.extras and QiscusCore.reachability are public vars. |
| `a810173` 2022-12-13 | update Qiscus Realtime | Ported in this PR (61e4e52) | QiscusRealtime dependency: superseded by 1.10.0. |
| `b887ee4` 2022-10-25 | new flow expiredToken and bump up version 1.10.0 | Ported in this PR (5021bac) | tokenExpiresAt, onRefreshToken (default no-op extension, source compatible), logout API, expiry check after /config (date compare). |
| `97658d5` 2022-09-26 | support xcode 14 | Not relevant | Xcode 14 project/version bump only. |
| `fb44a9a` 2022-09-20 | bump up version and update name func refreshToken | Ported in this PR (5021bac) | Public name refreshToken(). |
| `de6c761` 2022-09-13 | support expired token | Ported in this PR (5021bac) | refresh_user_token endpoint + refreshToken on QAccount. |
| `2138100` 2022-08-29 | support spm | Already present | V3 Package.swift + `Bundle.module` (QiscusCore.bundle). |
| `7286c71` 2022-07-14 | implement appConfig sync and syncEvent | Already present | enable_sync / enable_sync_event from /config gate the workers. |
| `19d1d35` 2022-06-21 | remove folder docs | Not relevant | Removes V2 docs folder. |
| `3d0e2c3` 2022-06-20 | prevent crash when download file | Ported in this PR (9e8102a) |  |
| `aa3a552` 2021-09-09 | prevent crash in ios 14.6 ++ | Already present | Optional bundle name + random MQTT client id (RealtimeManager.setup). |
| `7b07ae8` 2021-08-12 | handle close realtime connection without affecting sync interval | Already present | syncAuto / synchronize split in QiscusWorkerManager. |
| `b8ca634` 2021-08-03 | fix room name override from system_event | Already present | QMessage room name update skips System sender in single rooms. |
| `531d1c4` 2021-08-03 | implement feature open and close connection (manually) | Already present | openRealtimeConnection / closeRealtimeConnection + isEnableDisableRealtimeManually. |
| `94dfd33` 2021-05-20 | fix issue infinite retry send message when got error 400-599 | Already present | NetworkMessage marks 400-599 as failed. |
| `6c6b926` 2021-03-30 | implement new param in api getFileList | Already present | getFileList user/include/exclude extensions. |
| `0911ba2` 2021-03-26 | fix flow appConfig and getLB (sometimes connect to default realtime) | Already present | realtime.setup only after /config (also on error); unsubscribeRoomsChannel. |
| `93746bf` 2021-03-22 | support running in appExtention | Already present | UIApplication via value(forKeyPath:) (app extensions). |
| `2712295` 2021-01-21 | handle update message from other user | Already present | gotUpdatedMessage for messages updated by others. |
| `5a985da` 2021-01-20 | implement feature update message | Already present | update message API, topic and delegates. |
| `110c060` 2021-01-06 | fix room name not update | Already present | room name updated from message room_name. |
| `6058633` 2020-11-20 | implement feature roomType when call api getAllChatRooms and bump up version 1.5.8-rc.1 | Already present | getAllChatRooms roomType. |
| `cfa2721` 2020-11-18 | prevent crash different thread and bump up version 1.5.7 | Already present | Router main thread guard, sync dropped without user, sendPendingMessage split. |
| `fc0618c` 2020-11-18 | remove unused code | Not relevant | Comment-only change (removed host comments). |
| `fafdfec` 2020-10-09 | implement api getRoomUnreadCount and bump up version 1.5.6 | Already present | getRoomUnreadCount. |
| `e5e9bc3` 2020-09-23 | prevent subscribe typing in roomType channel and bump up version 1.5.6-rc.1 | Already present | typing not subscribed for channel rooms. |
| `36d97ad` 2020-09-09 | improve mechanisme update old message when username sender is change and bump up version 1.5.5 | Already present | QMessageStorage add() appends when the update misses. |
| `92c210e` 2020-08-26 | prevent send message type reply from system event and bump up version 1.5.5-rc.1 | Already present | reply to system_event refused. |
| `055bb49` 2020-08-19 | implement didReceiveRoomDelete from QiscusRealtime | Already present | didReceiveRoomDelete clears the room messages. |
| `8e9cf39` 2020-08-19 | fix response register and remove devicetoken | Already present | register/remove device token return the server value. |
| `da60756` 2020-08-18 | roleback to Qiscus.xcdatamodel | Already present | Current Core Data model is Qiscus.xcdatamodel. |
| `866fe90` 2020-08-12 | add param roomType in searchMessage and bump up version 1.5.4-rc.1 | Already present | searchMessage room_type / is_public. |
| `3b8ee6c` 2020-08-04 | fixing sync after sending pending message | Already present | lastCommentId updated after a pending message was sent. |
| `f5e2c87` 2020-08-03 | prevent crash | Already present | Router main thread completion; pending on background queue. |
| `b913829` 2020-08-03 | implement getFileList with param fileType | Already present | getFileList file_type. |
| `7a28693` 2020-07-28 | change defaultBrokerUrl and defaultRealtimeURL | Already present | default broker LB / realtime urls. |
| `c2ba856` 2020-07-28 | implement findChatRooms with limit and offset from db | Ported in this PR (4385f0a) |  |
| `c2f19bc` 2020-07-20 | disable s.resorces in podspec | Already present | podspec `s.resources` disabled (commented) in V3 too. |
| `b86abf5` 2020-07-20 | remove folder Carthage | Not relevant | Removes the V2 Carthage folder (not in the V3 repo). |
| `2eb1fe2` 2020-07-19 | update carthage | Not relevant | Carthage files of V2 (V3 has its own Cartfile, updated in 61e4e52). |
| `e49348d` 2020-07-19 | update params searchMessage, getFileList and change url getFileList | Already present | searchMessage / getFileList params and /file_list. |

## Not ported on purpose

- `d0bf236` / `9933d1d`: `QiscusThread.background` dispatching (and `loadData()` moved into it).
  V3 storages call `QiscusThread.background` and expect it to run synchronously.
- `3703f7e`: Room `unreadCount` Int16 -> Int64 in the Core Data model. Changing an attribute type
  needs a new model version and a migration; the value is clamped to Int16 instead.

## Version / README / docs only (no code to port)

- `c683bef` chore(release): bump version to 1.15.0
- `09c3244` bump up version 1.14.11
- `497666e` bump up version QiscusCore 1.14.7
- `8a3e86f` bump up version 1.14.4
- `e0375e4` update readme
- `961af8f` bump up version 1.10.1
- `c0be3b8` bump up version qiscus core 1.10.1
- `ac8f815` update string version 1.9.0
- `d29a819` bump up version 1.9.0
- `529b48e` Update README.md
- `e4dfec6` Update README.md
- `bf68574` update version stable
- `e1f8961` update qiscusCoreVersionNumber
- `4da21ce` bump up version 1.6.0 and update QiscusRealtime 1.4.3
- `a317a2c` bump up version 1.5.15
- `16ca5a9` bump up version 1.5.14
- `a6ea18b` bump up version 1.5.13
- `f4e646e` bump up version 1.5.12
- `eb88bea` bumb up version 1.5.11
- `def8a13` bump up version 1.5.11-beta.2
- `079b160` bump up version 1.5.10 and increase version QiscusRealtime
- `785fc9c` release version stable 1.5.8
- `06779e3` bump up version 1.5.4
- `e73bcef` bump up version 1.5.3
- `ffdd1cb` bump up version 1.5.2
- `59e8046` bump up version 1.5.1
- `ccc5d13` update readme
- `92c68eb` update readme
- `94dfc13` update link contact us and ticket
- `fc38f83` Update readme
- `f2a3f3f` Update README.md
