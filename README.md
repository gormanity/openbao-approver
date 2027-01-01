# OpenBao Approver

A macOS menu bar app for people who approve OpenBao control group requests. See which client wants access, check the server's record, and decide whether to approve. The requester keeps the wrapping token and handles the secret.

**0.2.0 technical preview** · macOS 13 or later · [MIT](LICENSE)

<img src="docs/request.png" width="360" alt="Unverified demo request with Start approval and Deny"> <img src="docs/details.png" width="360" alt="Expanded demo request with verified path, identity and operation">

## Try a request

Use a Mac with Xcode or Command Line Tools, Swift 5.9 or later, and `/usr/bin/python3`. From the repository root, run

```sh
./scripts/build.sh
open "build/OpenBao Approver.app" --args --demo
/usr/bin/python3 -B scripts/demo-run.py
```

Look for the shield in the menu bar. The demo uses synthetic data and needs no server, signing account or enrollment. Approving the demo can prompt for macOS authentication. The test child reports whether it received the synthetic field without displaying it.

## How approval works

1. A client sends a nonsecret accessor and display context through the [local bridge](integration/openbao_approver_bridge.py). The app labels the initial path as unverified.
2. Choose **Start approval…** to authenticate and retrieve the server's record. Check the path, requester and operation. The client supplies its own reason, field and command description.
3. **Approve…** requests fresh Keychain access. The app checks the server record again before submitting authorization. **Deny** signals a cooperating local requester to stop. The server request can remain pending until expiry.

The default requires authentication for review and again for approval. In Settings → Authentication, turn off **Require authentication to review requests** to use an optional [metadata reader](docs/integration.md#optional-automatic-review). Without a reader, authenticate manually and confirm the verified details in the same popup. Every approval still requires a human decision. The shield count and picker show requests ready for review. New arrivals wait for an active decision to finish.

Use ⌘1 to open Requests, ⌘F to search and ⌘, for Settings. Saved history defaults to Forever. You can shorten retention or clear completed records.

## Connect a server

Start with the [integration guide](docs/integration.md) and [security boundaries](SECURITY.md). Live mode requires a signed build, a dedicated approver identity and a requester that supports local delivery. The repository includes a bridge and synthetic client. It does not provision a production server.

## Verify a checkout

```sh
./scripts/test.sh
./scripts/validate.py --acceptance
```

The first command runs Swift and Python tests. The Swift tests require XCTest from full Xcode. On a Command Line Tools installation without XCTest, run `./scripts/test.sh python` and the standalone workflow and server checks listed in CI. The second adds workflow tests, macOS window and keyboard checks, and a disposable OpenBao 2.7.3 server on a Unix socket. It downloads a checksum-verified server archive on first use. Run it in a logged-in desktop session with Accessibility access for the test runner. Local reports go under `artifacts/validation/`.

[CI](.github/workflows/ci.yml) runs the headless tests and builds the demo. The disposable suite simulates Keychain outcomes. It cannot certify physical authentication, a real locked desktop or your deployment.

[Contributing](CONTRIBUTING.md) · [Release notes](docs/release-notes.md)
