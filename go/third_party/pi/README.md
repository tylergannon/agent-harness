# Pi port provenance

Gimbal added its first Pi harness on **September 25, 2026** in [PR #392](https://github.com/tylergannon/gimbal/pull/392). The native Go port landed later that day in [PR #394](https://github.com/tylergannon/gimbal/pull/394). Use the two upstream commits below as the starting points when comparing later Pi capabilities.

The Go implementation in `internal/pi` translates the established headless
Pi coding-agent stack from [earendil-works/pi](https://github.com/earendil-works/pi),
commit `d6af72e1857cfb10b41d8ff8e69f0d72b4cf6d31`.

Some modules use [sky-valley/pi](https://github.com/sky-valley/pi), commit
`e6b56e7223cfab707b21a0a19e0a9a2417ac960a`, as a translation reference.
Both projects are MIT licensed; their notices are retained beside this file.
