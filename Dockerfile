ARG GO_IMAGE=rancher/hardened-build-base:v1.26.11b1
ARG BCI_BUILD_IMAGE=registry.suse.com/bci/bci-base:16.1
ARG BCI_NANO_IMAGE=registry.suse.com/bci/bci-nano:16.1
ARG ENVOY_IMAGE=quay.io/cilium/cilium-envoy:v1.39.6-1794557904-dee711ff0e84b106edd0abcdd71961af1b870359
ARG CNI_IMAGE=rancher/hardened-cni-plugins:v1.10.0-build20261126
ARG ETCD_IMAGE=rancher/hardened-etcd:v3.7.1-k3s3-build20261126
ARG GOPS_TAG=v0.3.29
ARG K3S_ROOT_VERSION=v0.15.4

FROM ${ENVOY_IMAGE} AS envoy
FROM ${CNI_IMAGE} AS cni
FROM ${ETCD_IMAGE} AS etcd
FROM ${BCI_NANO_IMAGE} AS nano
FROM ${BCI_BUILD_IMAGE} AS bci

FROM ${GO_IMAGE} AS source
ARG TAG
RUN git clone --depth=1 https://github.com/cilium/cilium.git $GOPATH/src/github.com/cilium/cilium
WORKDIR $GOPATH/src/github.com/cilium/cilium
RUN git fetch --all --tags --prune
RUN git checkout tags/${TAG} -b ${TAG}
COPY go-mod-overrides ./go-mod-overrides
RUN --mount=type=cache,target=/go/pkg/mod go-mod-replacer -local ./go-mod-overrides

FROM source AS builder
ARG TARGETARCH
ENV GOFIPS140=v1.26.0
ENV CGO_ENABLED=0
COPY scripts/go-assert-fips.sh /usr/local/bin/go-assert-fips.sh
RUN apk add --no-cache binutils musl-dev
RUN --mount=type=cache,target=/root/.cache/go-build \
    make licenses-all && install -D -m 0644 LICENSE.all /licenses/LICENSE.all

# Preserve upstream's gops CLI for diagnosing running Cilium Go processes.
FROM builder AS gops
ARG GOPS_TAG
RUN git clone --depth=1 https://github.com/google/gops.git /tmp/gops
WORKDIR /tmp/gops
RUN git fetch --all --tags --prune
RUN git checkout "tags/${GOPS_TAG}" -b "${GOPS_TAG}"
RUN --mount=type=cache,target=/root/.cache/go-build --mount=type=cache,target=/go/pkg/mod \
    go-mod-replacer -local "$GOPATH/src/github.com/cilium/cilium/go-mod-overrides"
RUN --mount=type=cache,target=/root/.cache/go-build --mount=type=cache,target=/go/pkg/mod \
    mkdir -p /out/usr/bin \
    && GOARCH="$TARGETARCH" go build -o /out/usr/bin/gops .

RUN /usr/local/bin/go-assert-fips.sh /out/usr/bin/gops
RUN go-assert-static.sh /out/usr/bin/gops
RUN install -D -m 0644 LICENSE /out/licenses/gops-LICENSE

FROM builder AS component
ARG COMPONENT
RUN --mount=type=cache,target=/root/.cache/go-build \
    make GOARCH="$TARGETARCH" DESTDIR=/out NOSTRIP=1 \
        "build-container-$COMPONENT" "install-container-binary-$COMPONENT"

RUN case "$COMPONENT" in \
        operator-*) binary="/out/usr/bin/cilium-$COMPONENT" ;; \
        *) binary="/out/usr/bin/$COMPONENT" ;; \
    esac \
    && go-assert-fips.sh "$binary" \
    && go-assert-static.sh "$binary"

FROM scratch AS service-runtime
COPY --from=bci /etc/ssl/ca-bundle.pem /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /licenses/LICENSE.all /LICENSE.all
COPY --from=gops /out/usr/bin/gops /usr/bin/gops
COPY --from=gops /out/licenses/gops-LICENSE /licenses/gops-LICENSE
ENV GOPS_CONFIG_DIR=/tmp/gops
COPY --from=scratch --chmod=1777 / /runtime/tmp
COPY --from=scratch --chmod=1777 / /tmp

FROM service-runtime AS operator-image
COPY --from=component /out/ /

FROM service-runtime AS hubble-relay-image
COPY --from=component /out/ /
WORKDIR /tmp
USER 65532:65532
ENTRYPOINT ["/usr/bin/hubble-relay"]
CMD ["serve"]

FROM service-runtime AS clustermesh-apiserver-image
COPY --from=component /out/ /
COPY --from=etcd /usr/local/bin/etcd /usr/bin/etcd
COPY --from=source /src/cilium/clustermesh-apiserver/etcd-config.yaml /var/lib/cilium/etcd-config.yaml
COPY --from=scratch --chmod=777 / /var/run/cilium
USER 65532:65532
ENTRYPOINT ["/usr/bin/clustermesh-apiserver"]

FROM bci AS agent-packages
COPY --from=nano / /rootfs/
COPY --from=bci /etc/zypp/repos.d/ /rootfs/etc/zypp/repos.d/
COPY packages.txt /tmp/packages.txt
# Upstream uses the cilium-llvm image; install the same Clang and llc major version from openSUSE instead.
RUN zypper --root /rootfs addrepo --priority 120 https://download.opensuse.org/distribution/leap/16.1/repo/oss/ leap-oss \
    && zypper --gpg-auto-import-keys --root /rootfs install -y --no-recommends $(sed 's/#.*//' /tmp/packages.txt) \
    && rm -rf /rootfs/etc/zypp /rootfs/var/cache/zypp

FROM bci AS agent-builder
ARG TARGETARCH
COPY --from=builder /usr/local/go /usr/local/go
COPY --from=builder /go/src/github.com/cilium/cilium /src/cilium
COPY --from=builder /usr/local/bin/go-assert-fips.sh /usr/local/bin/go-assert-fips.sh
ENV PATH="/usr/local/go/bin:${PATH}" GOTOOLCHAIN=local GOFIPS140=v1.26.0
WORKDIR /src/cilium
RUN zypper --gpg-auto-import-keys install -y --no-recommends \
       binutils file findutils gawk gcc git glibc-devel-static make libatomic1 libstdc++6 \
    && zypper clean -a
RUN --mount=type=cache,target=/root/.cache/go-build \
    git config --global --add safe.directory /src/cilium \
    && make CGO_ENABLED=0 GOARCH="$TARGETARCH" DESTDIR=/out PKG_BUILD=1 NOSTRIP=1 \
        build-container install-container-binary install-bash-completion
# Check all installed executables so newly added Cilium binaries are covered automatically.
RUN find /out/usr/bin -type f -perm /111 -exec sh /usr/local/bin/go-assert-fips.sh {} + \
    && sh /usr/local/bin/go-assert-fips.sh /out/opt/cni/bin/cilium-cni \
    && find /out/usr/bin -type f -perm /111 -exec go-assert-static.sh {} + \
    && go-assert-static.sh /out/opt/cni/bin/cilium-cni \
    && install -m 0755 images/cilium/init-container.sh plugins/cilium-cni/install-plugin.sh plugins/cilium-cni/cni-uninstall.sh /out/

FROM builder AS tables
ARG K3S_ROOT_VERSION
RUN git clone --depth 1 --branch v3 https://github.com/kubernetes-sigs/iptables-wrappers.git /tmp/iptables-wrappers
WORKDIR /tmp/iptables-wrappers
RUN go-mod-replacer -local "$GOPATH/src/github.com/cilium/cilium/go-mod-overrides"
RUN GOARCH="$TARGETARCH" make build BIN_DIR=/out/usr/sbin
RUN /usr/local/bin/go-assert-fips.sh /out/usr/sbin/iptables-wrapper
RUN go-assert-static.sh /out/usr/sbin/iptables-wrapper
RUN install -D -m 0644 LICENSE /out/licenses/iptables-wrapper-LICENSE
RUN curl -fsSL "https://github.com/k3s-io/k3s-root/releases/download/${K3S_ROOT_VERSION}/k3s-root-xtables-${TARGETARCH}.tar" -o /tmp/xtables.tar \
    && tar -xf /tmp/xtables.tar -C /out/usr/sbin --strip-components=2 ./bin/xtables-legacy-multi

FROM nano AS cilium-image
COPY --from=agent-packages /rootfs/ /
COPY --from=builder /licenses/LICENSE.all /LICENSE.all
COPY --from=agent-builder /out/ /
COPY --from=gops /out/ /
COPY --from=tables /out/ /
COPY --from=envoy /usr/bin/cilium-envoy /usr/bin/cilium-envoy-starter /usr/bin/
COPY --from=cni /opt/cni/bin/loopback /cni/loopback
ENV PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    HUBBLE_SERVER=unix:///var/run/cilium/hubble.sock INITSYSTEM=SYSTEMD
RUN /usr/sbin/iptables-wrapper install \
    && /usr/sbin/xtables-legacy-multi iptables --version \
    && /usr/sbin/xtables-nft-multi iptables --version \
    && clang --version && llc --version && bpftool version && cilium-envoy --version
WORKDIR /home/cilium
CMD ["/usr/bin/cilium-dbg"]
