# Test image: the same tools as the bootc-mke3 image (Rocky 9 with socat, curl, flock).
FROM rockylinux:9
RUN dnf install -y -q socat util-linux findutils procps-ng openssl && \
    dnf install -y -q --allowerasing curl && dnf clean all
