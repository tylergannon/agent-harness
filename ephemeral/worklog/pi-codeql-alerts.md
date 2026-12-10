# Vendored Pi CodeQL alerts

decision: Use the main-branch SARIF data flow paths to narrow the OAuth finding. Both reported OAuth paths came from the Kimi host override or saved endpoint. Kimi and Google Vertex impersonation retain configurable HTTPS endpoints and use the existing pooled proxy transport with HTTPS enforced through redirects. The HTTP mock transport remains test-only.

decision: Keep the telemetry canary assertion and run it before comparing captured span fields. The assertion failure message describes the failure without interpolating the canary.

decision: Verify the changes locally and use a normal pull request from the clean default branch. Hosted CodeQL runs from protected main by schedule or owner dispatch.
