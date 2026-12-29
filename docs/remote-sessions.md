# Remote sessions in Rex4L — requirements draft

A user should be able to leave a build running on `devbox`, switch to a local shell, quit Rex4L, and later return to the same remote workspace. A remote session is a session owned by another Rex server, not a local pane running `ssh`.

## What the official client supports

| Area | Evidence from Rex |
| --- | --- |
| Discovery | Rex lists sessions by host. The sidebar supports filtering hosts and sessions, and distinguishes disconnected hosts. New Session can prompt for a host. |
| Host management | Add, reorder, connect, disconnect and remove saved hosts. Removing a host explicitly leaves its sessions running. Rex recognizes when two addresses reach the same server. |
| Access | Direct Rex and SSH connections. The app distinguishes unreachable hosts, authentication failures, host key changes, and servers that need an update. |
| Continuity | Programs continue on the host after a client disconnects. Other clients can open the same sessions. Remote terminals use the host's shell, files and programs. |

Reference: installed official macOS client (`/Applications/Rex.app`, action descriptions and UI messages), `rex` 1.0.1 (`hosts --help`, `hosts add --help`, bundled guide sections on hosts and SSH). These are documented capabilities, not a live test of reconnect or restart behavior. The following are proposed Rex4L requirements, not claims about Rex defaults.

## Proposed first release

### Find and use a session

- Show local sessions and sessions from saved Rex hosts together in the sidebar and session preview picker. Identify the host in both places and in the active status line. Two sessions named `work` must be distinguishable before and after selection.
- Allow keyboard selection and switching back to the previous session across hosts. Switching away does not disconnect or end a session.
- Let users create a session on a chosen host, including a connected host with no sessions. Show the destination before creation. Never silently create it locally if the host is unavailable.
- Existing window, split, focus, zoom, copy, rename and close actions should work in remote sessions. Session and pane actions must affect only the intended host. Reflect changes made by another client.

### Lose and recover a connection

- Distinguish connecting, connected but empty, unavailable and intentionally disconnected hosts. One slow or offline host must not prevent use of the others.
- If the active host drops, identify it, mark any retained preview as stale and stop accepting terminal input for it. Never redirect keystrokes to another shell or replay them after reconnecting.
- Explain what failed and offer a relevant next step: retry, check login or trust, or check the remote Rex server. Do not silently accept a changed host identity.
- After reconnecting, show the current remote workspace. If the session ended elsewhere, say so and offer the host's remaining sessions. Do not substitute a new session with the same name.
- Disconnecting, forgetting a host and quitting Rex4L must leave remote work running. Ending a session is a separate, explicit action.

### Remember state

- Remember saved hosts across launches, even if offline. Keep intentionally disconnected hosts disconnected until the user reconnects them.
- Keep Rex4L preferences such as preview placement and pane zoom separate for each host and session. Do not lose them on a temporary outage.
- Treat live sessions, windows, panes and processes as belonging to the remote host. Restarting Rex4L should not recreate them or restore an obsolete layout over changes made elsewhere.

## Decisions for discussion

1. **Host setup:** Start with hosts already saved in Rex and offer connect/disconnect/retry, or require add/edit/remove in Rex4L from day one? Starting with saved hosts keeps setup out of the session picker.
2. **Startup:** Reopen the last active remote session or always start locally? If the last host is offline, show the picker with its status rather than dropping the user into an unexpected shell.
3. **Recovery:** Automatically retry unexpected outages or wait for an explicit retry? Intentional disconnection should never trigger automatic retry.
4. **Picker layout:** Group previews by host or keep one freely arranged canvas with host labels? The latter preserves Rex4L's existing drag-to-arrange workflow.

Remote server installation, pairing, host-list sync management, file transfer, port forwarding, agent forwarding and running panes on different hosts within one session are separate features, not prerequisites for opening a remote session.
