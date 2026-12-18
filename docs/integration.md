# Connecting a test deployment

## Server prerequisites

Use a disposable deployment first. The root namespace expects KV v2 reads under `kv/data/approval/<role>/<path>`. Project support is experimental and expects `<namespace>/secrets/data/approval/<role>/<path>`. The disposable suite exercises the root namespace.

Configure OpenBao control groups to require a separate approving identity and disallow self-authorization. Use a dedicated userpass account with short-lived tokens, membership in the approving group and no KV or unwrap permissions. Review the [sample policy](../integration/approver-policy.hcl). The [disposable fixture](../Tests/Integration/disposable_bao.py) illustrates both roles and the gate. Its one-share initialization and local listener are for testing only.

## Build for one deployment

Copy [endpoint.example.json](../endpoint.example.json) to a private location outside the checkout. Set the DNS name on the TLS certificate, the IP address to connect to, the HTTPS port and the userpass account name. Keep passwords and tokens out of the file. The build embeds these four settings in the signed bundle.

Register your own bundle identifier and obtain a matching Developer ID Application identity and macOS provisioning profile with a Keychain access group for that identifier. Replace the example paths and ID below.

```sh
APPROVER_ENDPOINT="$HOME/.config/approver/endpoint.json" \
APPROVER_BUNDLE_ID="org.example.MyApprover" \
/usr/bin/python3 -B scripts/sign-local.py "$HOME/Profiles/Approver.provisionprofile"
open "build/OpenBao Approver.app" --args --live
```

Quit any existing demo first. In Settings, enroll the dedicated approver privately. Use the same signing team, app ID, server and account on updates. Use a distinct app ID for a different server. Only run one live instance per macOS account because the inbox and history are shared.

## Requester contract

Import [the Python bridge](../integration/openbao_approver_bridge.py) in your trusted client. Keep the wrapping token in the requester. Stop if the expected control group response is missing. For a synthetic request, pass only its accessor and nonsecret context.

```python
context = bridge.request_context(
    "Verify staging health", "value", "health check", "/tmp",
    credential_path="kv/data/approval/operator/test",
)
bridge.handoff(accessor, app_path, context=context, mode="live")
```

Use an absolute path to the installed app. Stop on any delivery error. A receipt confirms delivery only. Check `bridge.cancelled(accessor)` and the deadline while waiting and again before starting a child. Require successful server unwrap before releasing a field. Never log response bodies or pass the wrapping token to the app. Revoke temporary requester tokens on exit.

Test denial and expiry before trying a synthetic approval. Confirm the requester starts no child in either negative case. The human approver should independently inspect the verified request and operate both authentication prompts.
