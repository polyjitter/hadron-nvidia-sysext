# NVIDIA driver as a Hadron sysext (x86_64 discrete GPU)
# HADRON_VERSION must match the release the GPU node runs.
ARG HADRON_VERSION=v0.6.3
ARG NVIDIA_VERSION=620.85.02
ARG JOBS=4
ARG TARGETARCH=amd64
ARG KERNEL_ARCH=x86_64

# ---- Kernel modules ----
FROM ghcr.io/kairos-io/hadron-toolchain:${HADRON_VERSION} AS modules-builder
ARG JOBS
ARG KERNEL_ARCH
ARG NVIDIA_VERSION
WORKDIR /build
# kernel.org names x.y.0 releases "x.y", so strip a trailing .0
RUN set -e; kver=$(cat /usr/share/kernel-misc/kernel-version); \
    case "$kver" in *.*.0) kver=${kver%.0} ;; esac; \
    curl -fL https://cdn.kernel.org/pub/linux/kernel/v${kver%%.*}.x/linux-${kver}.tar.xz -o linux.tar.xz; \
    tar -xf linux.tar.xz; rm linux.tar.xz; mv linux-${kver} linux
WORKDIR /build/linux
RUN cp /usr/share/kernel-misc/kernel-config .config
RUN ./scripts/config --disable MODULE_SIG
RUN ./scripts/config --disable MODULE_SIG_ALL
RUN ARCH=${KERNEL_ARCH} make -s olddefconfig
RUN ARCH=${KERNEL_ARCH} make -s -j${JOBS} modules_prepare
RUN cp /usr/share/kernel-misc/Module.symvers .
WORKDIR /build
RUN curl -fL https://github.com/NVIDIA/open-gpu-kernel-modules/archive/refs/tags/${NVIDIA_VERSION}.tar.gz --output nvidia.tar.gz
RUN tar -xf nvidia.tar.gz && rm nvidia.tar.gz && mv open-gpu-kernel-modules-${NVIDIA_VERSION} nvidia-modules
WORKDIR /build/nvidia-modules
ENV CFLAGS="-Os -pipe"
ENV LDFLAGS="--gc-sections --as-needed"
RUN ARCH=${KERNEL_ARCH} KERNEL_UNAME="$(cat /usr/share/kernel-misc/kernel-release)" SYSSRC=/build/linux SYSOUT=/build/linux make -s -j${JOBS} modules
RUN ARCH=${KERNEL_ARCH} KERNEL_UNAME="$(cat /usr/share/kernel-misc/kernel-release)" SYSSRC=/build/linux SYSOUT=/build/linux ZSTD_CLEVEL=19 INSTALL_MOD_PATH="/output" INSTALL_MOD_STRIP=1 DEPMOD=true make -s -j${JOBS} modules_install

# ---- Userspace, glibc and firmware ----
FROM ubuntu:24.04 AS nvidia-builder
ARG NVIDIA_VERSION
ARG TARGETARCH
ARG OUTPUT=/output
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get install -y ca-certificates curl xz-utils libstdc++6 libgcc-s1 nvidia-modprobe && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /work
RUN if [ "$TARGETARCH" = "amd64" ]; then \
    curl -fL https://developer.download.nvidia.com/compute/nvidia-driver/redist/nvidia_driver/linux-x86_64/nvidia_driver-linux-x86_64-${NVIDIA_VERSION}-archive.tar.xz -o nvidia.tar.xz; \
    elif [ "$TARGETARCH" = "arm64" ]; then \
    curl -fL https://developer.download.nvidia.com/compute/nvidia-driver/redist/nvidia_driver/linux-sbsa/nvidia_driver-linux-sbsa-${NVIDIA_VERSION}-archive.tar.xz -o nvidia.tar.xz; \
    else echo "Unsupported architecture: $TARGETARCH" && exit 1; \
    fi
RUN tar -xf nvidia.tar.xz --strip-components=1 && rm nvidia.tar.xz

RUN mkdir -p ${OUTPUT}/usr/libc/lib \
             ${OUTPUT}/usr/bin \
             ${OUTPUT}/usr/lib/firmware/nvidia/${NVIDIA_VERSION} \
             ${OUTPUT}/etc/modprobe.d/ \
             ${OUTPUT}/etc/udev/rules.d

RUN set -eux; \
  for f in \
    libcuda.so* libnvidia-ml.so* libnvidia-ptxjitcompiler.so* libnvidia-nvvm.so* \
    libnvidia-nvvm70.so* libnvidia-gpucomp.so* libnvidia-rtcore.so* libnvoptix.so* \
    libcudadebugger.so* libnvcuvid.so* libnvidia-opencl.so* libOpenCL.so* \
    libnvidia-sandboxutils.so* libnvidia-tls.so* libnvidia-api.so* libnvidia-allocator.so* \
  ; do \
    cp -L lib/$f ${OUTPUT}/usr/libc/lib/ 2>/dev/null || true; \
  done

RUN cd ${OUTPUT}/usr/libc/lib && \
  for real in lib*.so.*.*; do \
    base=$(echo "$real" | sed -E 's/\.so\..*/.so.1/'); \
    ln -sf "$real" "$base"; \
  done

RUN cp -a sbin/nvidia-smi sbin/nvidia-cuda-mps-server sbin/nvidia-cuda-mps-control ${OUTPUT}/usr/bin/
RUN cp -a /usr/bin/nvidia-modprobe ${OUTPUT}/usr/bin/nvidia-modprobe

RUN printf 'SUBSYSTEM=="module", ACTION=="add", KERNEL=="nvidia", RUN+="/usr/bin/nvidia-modprobe -c 0"\nSUBSYSTEM=="module", ACTION=="add", KERNEL=="nvidia_uvm", RUN+="/usr/bin/nvidia-modprobe -u"\n' \
    > ${OUTPUT}/etc/udev/rules.d/71-nvidia.rules

RUN set -eux; \
    if [ "$TARGETARCH" = "amd64" ]; then \
        DIR_ARCH="x86_64"; FILE_ARCH="x86-64"; \
    elif [ "$TARGETARCH" = "arm64" ]; then \
        DIR_ARCH="aarch64"; FILE_ARCH="aarch64"; \
    else echo "Unsupported architecture: $TARGETARCH" && exit 1; \
    fi; \
    GLIBC=/lib/${DIR_ARCH}-linux-gnu; \
    cp -L $GLIBC/ld-linux-${FILE_ARCH}.so* ${OUTPUT}/usr/lib/; \
    for lib in libc.so.6 libpthread.so.0 libm.so.6 libdl.so.2 librt.so.1 libresolv.so.2 \
               libstdc++.so.6 libgcc_s.so.1 libnsl.so.1 libcrypt.so.1; do \
        cp -L $GLIBC/$lib ${OUTPUT}/usr/libc/lib/; \
    done

RUN echo "/usr/libc/lib" > ${OUTPUT}/etc/ld.so.conf
RUN cp -a firmware/* ${OUTPUT}/usr/lib/firmware/nvidia/${NVIDIA_VERSION}/
RUN echo "blacklist nouveau" > ${OUTPUT}/etc/modprobe.d/blacklist-nouveau.conf
# Real glibc ldconfig, needed by the container toolkit hook
RUN cp -a /sbin/ldconfig.real ${OUTPUT}/usr/bin/ldconfig

FROM ghcr.io/kairos-io/hadron:${HADRON_VERSION} AS sysext-collect
COPY --from=modules-builder /output/ /usr/
COPY --from=modules-builder /output/ /sysext/usr/
COPY --from=nvidia-builder /output/usr/ /sysext/usr/
COPY --from=nvidia-builder /output/etc/ /tmp/etc/
RUN set -eu; \
    kver=$(ls /sysext/usr/lib/modules | head -1); \
    test -f /usr/lib/modules/$kver/modules.builtin; \
    depmod -a "$kver"; \
    cp /usr/lib/modules/$kver/modules.* /sysext/usr/lib/modules/$kver/; \
    mkdir -p /sysext/usr/lib/modprobe.d /sysext/usr/lib/udev/rules.d \
             /sysext/usr/lib/systemd/system /sysext/usr/share/nvidia; \
    cp /tmp/etc/modprobe.d/* /sysext/usr/lib/modprobe.d/; \
    cp /tmp/etc/udev/rules.d/* /sysext/usr/lib/udev/rules.d/; \
    cp /tmp/etc/ld.so.conf /sysext/usr/share/nvidia/; \
    printf '%s\n' '[Unit]' 'Description=Activate NVIDIA sysext' 'After=systemd-sysext.service' \
      '[Service]' 'Type=oneshot' \
      'ExecStart=/usr/bin/ldconfig -f /usr/share/nvidia/ld.so.conf' \
      'ExecStart=/usr/bin/udevadm control --reload' \
      'ExecStart=/usr/sbin/modprobe nvidia' \
      'ExecStart=/usr/sbin/modprobe nvidia_uvm' \
      'ExecStart=/usr/bin/nvidia-modprobe -c 0' \
      'ExecStart=/usr/bin/nvidia-modprobe -u' \
      > /sysext/usr/lib/systemd/system/nvidia-sysext.service
      
FROM scratch AS sysext
COPY --from=sysext-collect /sysext/ /
