# Third-party notices

Headroom is licensed under GPL-3.0 (see `LICENSE`). Parts of it are derived from the
open-source projects below, whose licenses require their notices to travel with the code.

## T3 Code

- Upstream: https://github.com/pingdotgg/t3code
- License: MIT

Derived files in this repository, with the upstream sources their comments name:

| Headroom file | Upstream source |
|---|---|
| `Sources/HeadroomCore/Sync/TailscaleHostClassification.swift` | `packages/tailscale/src/tailscale.ts`, `apps/server/src/environment/DirectEndpoints.ts`, `apps/server/src/startupAccess.ts` |
| `Sources/HeadroomCore/Sync/DirectSyncPairingURL.swift` | `apps/mobile/src/features/connection/pairing.ts`, `packages/contracts` (`PAIRING_CODE_ALPHABET`) |
| `Sources/HeadroomCore/Sharing/TailscaleCLI.swift` | `packages/tailscale/src/tailscale.ts` (`TailscaleStderrDiagnostic`) |
| `Sources/HeadroomCore/Sharing/DirectSyncEndpointResolver.swift` | `tailscaleEndpointProvider.ts` (today at `apps/desktop/src/backend/tailscaleEndpointProvider.ts`), `apps/server/src/environment/DirectEndpoints.ts` |
| `Sources/HeadroomCore/Sharing/DirectSyncAuthStore.swift` | the pairing code alphabet from `packages/contracts` (`PAIRING_CODE_ALPHABET`) |

```
MIT License

Copyright (c) 2026 T3 Tools Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
