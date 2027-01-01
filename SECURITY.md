# Security and reporting

This preview assumes a trusted Mac, trusted signing process and independently administered OpenBao policies. A local process running as the same user can submit misleading requests and tamper with local history. Treat all requester descriptions as untrusted. Verify the server identity, operation and path before approving. The server does not attest to the proposed command or selected field.

The app uses a user-presence-protected Keychain entry. Its Python transport receives the approver password over a pipe, connects to the configured address with hostname verification, and attempts to revoke its short-lived token after use. Credentials exist briefly in process memory. No secure memory erasure or app sandbox is claimed.

Optional automatic review uses a separate device-only Keychain item available while unlocked without a user-presence prompt. A local sender can trigger metadata lookups. Restrict the reader to inspection and token revocation. Keep approval credentials protected by user presence. The app rechecks verified metadata before authorization and falls back to manual verification if inspection is unavailable.

The local inbox carries display metadata. History and denial receipts live under `~/Library/Application Support/OpenBao Approver/`. Clearing history retains replay markers and denial receipts. Local denial cannot revoke a released credential or stop an unrelated token holder. Inspect server state after an uncertain authorization result.

Report vulnerabilities privately through GitHub's **Report a vulnerability** feature if enabled. Otherwise ask the maintainer for a private channel without disclosing exploit details. Use synthetic reproductions. Never include credentials, real request metadata, private server addresses, profiles or raw logs.
