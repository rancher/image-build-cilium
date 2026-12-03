# image-build-cilium

This repository builds the Cilium images used by RKE2 from the upstream version
in `TAG`, using `rancher/hardened-build-base`. Images:

| Image | Purpose |
| --- | --- |
| `rancher/hardened-cilium-cilium` | Agent and Cilium CNI |
| `rancher/hardened-cilium-clustermesh-apiserver` | ClusterMesh API server |
| `rancher/hardened-cilium-hubble-relay` | Hubble Relay |
| `rancher/hardened-cilium-operator-aws` | AWS operator |
| `rancher/hardened-cilium-operator-azure` | Azure operator |
| `rancher/hardened-cilium-operator-generic` | Generic operator |

Standalone Envoy, CertGen, Hubble UI and CNI plugins are maintained separately.
These images do not change RKE2's references.

## Building and scanning

Requires Docker Buildx and Trivy.

```sh
make image-build
make image-scan-hubble-relay
```

Builds default to the local architecture. Set `TARGET_PLATFORMS` for a native
or emulated builder. `TAG` defaults to the upstream version plus
`-buildYYYYMMDD` in UTC; `REPO` changes the registry and namespace.

Scans print results, including unfixed vulnerabilities.
Set `SCAN_IMAGE` to an image or digest.
Scanner errors fail the scan; findings do not. Scans may miss vulnerabilities
in copied static native binaries.

## Runtime and dependencies

- **Agent:** BCI Nano with networking and native tools from `packages.txt`. Instead 
  of using dedicated LLVM and bpftool images we rely on openSUSE LLVM and BCI bpftool
  packages. LLVM tracks upstream's major version; review bpftool compatibility
  when updating Cilium.
- **Envoy:** copied from upstream.
- **CNI and iptables:** hardened CNI loopback and k3s-root legacy iptables.
- **Operators, Relay, ClusterMesh:** scratch images; ClusterMesh uses hardened
  etcd. Test compatibility when updating etcd.
- **Diagnostics:** upstream `gops`, controlled by `GOPS_TAG`.
- **Go:** shared `go-mod-overrides` and hardened build-base policy; review
  overrides when updating upstream or the toolchain.
- **Crypto:** Go binaries built here use `GOFIPS140=v1.26.0` with CGO disabled.
  `scripts/go-assert-fips.sh` checks the recorded setting. No FIPS validation
  is claimed.
