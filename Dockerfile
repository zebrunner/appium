# check=skip=SecretsUsedInArgOrEnv
# STF_AUTH_TOKEN is declared empty as documentation of the supported env vars; the real value is passed at runtime
# The base image by its tag and its digest (the tag documents the release, the digest pins its content: the one of its
# linux/amd64 image, so a build of another platform stops below with the reason); a new release needs the patch of
# files/patch ported and the npm lockfiles written again (scripts/npm-locks.sh)
FROM appium/appium:v3.9.1-p1@sha256:56a223770abc38e64c16a020f8141a27e6440f8172a7b0ffe05b603c16857983 AS base

# The base image is linux/amd64 only (Android platform-tools, OpenJDK path): another platform would build
# an image with amd64 binaries, so the build stops
ARG TARGETARCH
RUN if [ -n "${TARGETARCH}" ] && [ "${TARGETARCH}" != "amd64" ]; then \
      echo "[error] the image is linux/amd64 only: the base image appium/appium is amd64 only, got ${TARGETARCH}" >&2; \
      exit 1; \
    fi

# The files of the base image the image does not use: its own drivers (~/.appium, Appium of APPIUM_HOME is used), the
# Android cmdline-tools (sdkmanager, avdmanager, apkanalyzer: the drivers use adb and the build-tools), the caches of
# npm and node-gyp and its start script; the stage is only copied, the image sets its own users
# hadolint ignore=DL3002
USER root
RUN rm -rf /home/androidusr/.appium /home/androidusr/.npm /home/androidusr/.cache/node-gyp \
      /home/androidusr/appium-docker-android /opt/android/cmdline-tools

# The base image squashed into one layer without the files above and the ones its layers deleted or replaced
# (~0.8 GB less), with the configuration of the base image the image uses
FROM scratch AS appium
# the squash itself: the whole file system of the base stage
# hadolint ignore=DL3067
COPY --from=base / /
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/opt/android/platform-tools:/opt/android/build-tools \
    JAVA_HOME=/usr/lib/jvm/java-25-openjdk-amd64 \
    ANDROID_HOME=/opt/android \
    TZ=UTC
WORKDIR /home/androidusr
EXPOSE 4723

# The layers go from the rarely to the often changed ones: the packages and the drivers are kept in the build
# cache when the env vars, the scripts or the patch change

USER root

# Additional tools
RUN export DEBIAN_FRONTEND=noninteractive && \
    apt-get update && \
    apt-get -y install --no-install-recommends \
        iputils-ping nano jq telnet netcat-traditional curl ffmpeg \
        libimobiledevice-utils libimobiledevice-1.0-6 socat inotify-tools openssh-client fonts-dejavu-core && \
    # androidusr of a base image may be a sudoer without a password: the user of Appium gets no root
    export SUDO_FORCE_REMOVE=yes && apt-get -y purge sudo && \
    case " $(id -nG androidusr) " in *" sudo "*) gpasswd -d androidusr sudo ;; esac && \
    rm -rf /var/lib/apt/lists/*

# The Appium of the base image: the drivers are installed and the patch is copied into APPIUM_HOME (the base
# image keeps its own drivers in ~/.appium); a new base image may move Appium, tests/image_test.sh checks it
ENV APPIUM_HOME=/usr/local/lib/node_modules/appium
RUN appium_dir="$(dirname "$(readlink -f "$(command -v appium)")")" && \
    if [ "${appium_dir}" != "${APPIUM_HOME}" ]; then \
      echo "[error] APPIUM_HOME is ${APPIUM_HOME} but the Appium of the base image is in ${appium_dir}" >&2; \
      exit 1; \
    fi

# The dir of the Playwright driver of the image (README.md#playwright), a local devDependency of APPIUM_HOME
ARG PLAYWRIGHT_DIR=/opt/playwright
RUN mkdir -p ${PLAYWRIGHT_DIR}/driver && \
    chown -R androidusr:androidusr ${PLAYWRIGHT_DIR}

USER androidusr

COPY --chown=androidusr:androidusr files/playwright/package.json files/playwright/package-lock.json ${PLAYWRIGHT_DIR}/driver/

# The drivers and the modules of APPIUM_HOME exactly as files/npm/appium has them (scripts/npm-locks.sh writes its
# lockfile): its package.json is the one of Appium of the base image (a base image of another Appium stops the build)
# with the drivers as devDependencies and the overrides of the modules with a security fix (a dependency of Appium
# overridden by its reference, "ws": "$ws", has another version), and npm ci checks every package against the
# integrity of the lockfile. No install scripts run: sharp and the tun/tap module of appium-ios-remotexpc have
# prebuilt binaries, the postinstall of Appium installs the extensions of an npm option not given. No peer
# dependencies: the peer of the extensions is the Appium of APPIUM_HOME, linked into them as `appium driver install`
# does. npm ci also installs the modules a driver bundles that the lockfile leaves out (the bundled copies of the
# overridden modules: npm does not override them), files/npm/exact-tree.js removes them and the driver uses the module
# of APPIUM_HOME. appium-ios-remotexpc of the devDependencies is the module of the XCUITest driver for the devices of
# iOS 18 and newer (the crash reports, AFC, ...), the driver finds it in APPIUM_HOME. The npm cache of the install is
# not kept in the layer.
RUN --mount=type=bind,source=files/npm,target=/tmp/npm \
    node -e "const fs = require('node:fs'); \
      const base = JSON.parse(fs.readFileSync(process.env.APPIUM_HOME + '/package.json', 'utf8')); \
      const npmPkg = JSON.parse(fs.readFileSync('/tmp/npm/appium/package.json', 'utf8')); \
      const {devDependencies, overrides = {}, ...pkg} = npmPkg; \
      for (const name of Object.keys(overrides)) { \
        if (overrides[name] === '$' + name && name in base.dependencies) { \
          pkg.dependencies[name] = base.dependencies[name]; \
        } \
      } \
      if (JSON.stringify(pkg) !== JSON.stringify(base)) { \
        console.error('[error] files/npm/appium/package.json is not the one of Appium ' + base.version + \
          ' of the base image: run scripts/npm-locks.sh'); \
        process.exit(1); \
      }" && \
    cp /tmp/npm/appium/package.json /tmp/npm/appium/package-lock.json ${APPIUM_HOME}/ && \
    npm ci --prefix ${APPIUM_HOME} --ignore-scripts --legacy-peer-deps --no-audit --no-fund --update-notifier=false \
        --loglevel=error && \
    node /tmp/npm/exact-tree.js ${APPIUM_HOME} && \
    for extension in appium-uiautomator2-driver appium-xcuitest-driver; do \
      ln -s ${APPIUM_HOME} ${APPIUM_HOME}/node_modules/${extension}/node_modules/appium; \
    done && \
    npm cache clean --force
# the XCUITest driver loads appium-ios-remotexpc as it does in a session
RUN node -e "require(process.env.APPIUM_HOME + '/node_modules/appium-xcuitest-driver/build/lib/device/remotexpc-utils.js') \
        .getRemoteXPCServices().then((s) => { if (typeof s.startCrashReportsService !== 'function') process.exit(1); })"

# Set environment variables
ENV ANDROID_DEVTOOLS_PORT=9222

ENV \
    # Device data
    PLATFORM_NAME="" \
    DEVICE_UDID="" \
    # the STF API for the status of the device (NODE_REGISTRATION_TOKEN, or else the deprecated STF_AUTH_TOKEN)
    STF_API_URL="" \
    STF_AUTH_TOKEN="" \
    # the TLS of the STF API: the pinned key of MCloud (mcloud-agent), else a verified certificate (the CAs of Node.js
    # and the chain of MCloud); STF_TLS_INSECURE=true: no verification of the chain and the name for the STF API only
    MCLOUD_TLS_PIN="" \
    MCLOUD_CA_PEM="" \
    STF_TLS_INSECURE=false \
    # the id of an external orchestrator of the device (e.g. on-demand emulators): the name of the recording artifacts
    ROUTER_UUID="" \
    # Appium settings
    APPIUM_PORT=4723 \
    APPIUM_APPS_DIR=/opt/appium-storage \
    APPIUM_CONFIG_DIR=/opt/config \
    APPIUM_APP_WAITING_TIMEOUT=600 \
    APPIUM_MAX_LOCK_FILE_LIFETIME=1800 \
    APPIUM_APP_FETCH_RETRIES=3 \
    APPIUM_APPS_MAX_AGE=7 \
    APPIUM_APPS_MIN_FREE=10 \
    # the prepared copies of the apps of the sessions in the container (e.g. the .app unzipped into /tmp)
    APPIUM_APPS_CACHE_MAX_ITEMS=8 \
    APPIUM_APPS_CACHE_MAX_AGE=1440 \
    APPIUM_CLI="" \
    APPIUM_APP_SIZE_DISABLE=false \
    APPIUM_PLUGINS="" \
    RELAXED_SECURITY="" \
    ADB_SHELL="" \
    DEFAULT_CAPABILITIES="" \
    # Android settings
    REMOTE_ADB_HOST=connector \
    ADB_SERVER_SOCKET=tcp:connector:5037 \
    ADB_PORT=5037 \
    # Chromedriver settings
    CHROMEDRIVER_AUTODOWNLOAD=true \
    CHROMEDRIVER_PORT=8200 \
    # Chromedriver devtools port: ANDROID_DEVTOOLS_PORT of the build, another port at runtime needs CHROME_OPTIONS too
    CHROME_OPTIONS="\"androidDevToolsPort\": ${ANDROID_DEVTOOLS_PORT}" \
    # Log settings
    LOG_LEVEL=info \
    LOG_DIR=/tmp/log \
    TASK_LOG=/tmp/log/appium.log \
    LOG_FILE=session.log \
    # iOS settings
    WDA_HOST=connector \
    WDA_PORT=8100 \
    MJPEG_PORT=8101 \
    DEVICE_TIMEOUT=300 \
    WDA_LOG_FILE=/tmp/log/wda.log \
    SHARE_WDA_LOG=false \
    # Video recording settings
    BROADCAST_HOST=device \
    BROADCAST_PORT=2223 \
    FFMPEG_OPTS="" \
    RECORD_ARTIFACTS=true \
    # the watchdog of the recordings without a session end: the period, the age of a marker of a session unknown to
    # Appium, the checks an ffmpeg without a session survives
    RECORDING_WATCHDOG_SEC=60 \
    RECORDING_STALE_SEC=600 \
    RECORDING_ORPHAN_CHECKS=5 \
    # iOS: the MJPEG relay repeats the last frame of WDA after this pause, without a frame of the stream after the
    # delay the first frame is a screenshot
    MJPEG_RELAY_HEARTBEAT_MS=500 \
    MJPEG_RELAY_FIRST_FRAME_MS=1000 \
    # the card of the session before its video and the time stamp of the frames, the location shown on the card
    RECORDING_CARD=false \
    RECORDING_CARD_SEC=3 \
    RECORDING_TIMESTAMP=false \
    DEVICE_LOCATION="" \
    # the registration in mcloud-grid
    CONNECT_TO_GRID="" \
    SELENIUM_HOST="" \
    SELENIUM_PORT="" \
    SELENIUM_PROTOCOL=http \
    STF_PROVIDER_HOST="" \
    NODE_REGISTRATION_TOKEN="" \
    # Timeout settings
    UNREGISTER_IF_STILL_DOWN_AFTER=3000 \
    # Usbmuxd settings "host:port"
    USBMUXD_SOCKET_ADDRESS=connector:2222 \
    # iOS: a device without usbmuxd (a simulator, a WDA relayed by the connector)
    WIRELESS=false \
    # Simulators: xcrun of the macOS host over ssh through the connector
    DEVICE_CONNECTION="" \
    HOST_SSH_USER="" \
    HOST_SSH_HOST=connector \
    HOST_SSH_PORT=22 \
    HOST_SSH_KEY=/opt/zebrunner/ssh/id_ed25519 \
    # Debug mode settings
    LOGGER_LEVEL=INFO \
    DEBUG=false \
    DEBUG_TIMEOUT=3600 \
    VERBOSE=false

USER root

# The dirs of the apps, the configs, the logs and the entrypoint; the usbmuxd socket forwarded by ios.sh is in
# a dir of androidusr, /var/run is root only; xcrun of the simulators mirrors the app paths of the macOS host in /Users
# and /Library/Developer/CoreSimulator
ARG ENTRYPOINT_DIR=/opt/entrypoint
RUN mkdir -p ${APPIUM_APPS_DIR} ${APPIUM_CONFIG_DIR} ${LOG_DIR} /tmp/usbmuxd ${ENTRYPOINT_DIR} /Users /Library/Developer/CoreSimulator ${PLAYWRIGHT_DIR} && \
    chown -R androidusr:androidusr ${APPIUM_APPS_DIR} ${APPIUM_CONFIG_DIR} ${LOG_DIR} /tmp/usbmuxd ${ENTRYPOINT_DIR} /Users /Library/Developer/CoreSimulator ${PLAYWRIGHT_DIR} && \
    ln -s /tmp/usbmuxd/usbmuxd /var/run/usbmuxd && \
    ln -s /usr/local/bin/xcrun /usr/local/bin/lipo

USER androidusr

# The 'Playwright' automation of the Android devices (README.md#playwright): the driver (linked into APPIUM_HOME) with
# the modules of its lockfile (files/playwright, as the drivers above; not the peer Appium: the one of APPIUM_HOME is
# linked into it) and the APKs of the Playwright driver of the device in PLAYWRIGHT_BROWSERS_PATH; the other Playwright
# versions of PLAYWRIGHT_VERSIONS (the stable releases up to the bundled one) are installed on demand into
# PLAYWRIGHT_CACHE_DIR of the container, not into the shared storage
ENV PLAYWRIGHT_BROWSERS_PATH=${PLAYWRIGHT_DIR}/browsers \
    PLAYWRIGHT_CACHE_DIR=${PLAYWRIGHT_DIR}/cache \
    PLAYWRIGHT_VERSIONS=">=1.40.0 <1.66.0"
RUN --mount=type=bind,source=files/npm/exact-tree.js,target=/tmp/exact-tree.js \
    npm ci --prefix ${PLAYWRIGHT_DIR}/driver --omit=dev --ignore-scripts --legacy-peer-deps --no-audit --no-fund \
        --update-notifier=false --loglevel=error && \
    node /tmp/exact-tree.js ${PLAYWRIGHT_DIR}/driver && \
    ln -s ${APPIUM_HOME} ${PLAYWRIGHT_DIR}/driver/node_modules/appium && \
    node ${PLAYWRIGHT_DIR}/driver/node_modules/playwright-core/cli.js install android && \
    npm cache clean --force
COPY --chown=androidusr:androidusr files/playwright/lib/ ${PLAYWRIGHT_DIR}/driver/lib/
# the drivers Appium finds in APPIUM_HOME, the Playwright one through its link
RUN appium driver list && \
    appium plugin list

# Video recorder script, device modules & Zebrunner MCloud node config generator
COPY --chown=androidusr:androidusr \
    files/module/start-capture-artifacts.sh \
    files/module/recording.sh \
    files/module/recording-card.sh \
    files/assets/zebrunner-logo.png \
    files/util/debug.sh \
    files/util/logger.sh \
    files/util/mjpeg-relay.js \
    files/module/android.sh \
    files/module/ios.sh \
    files/config/zbr-config-check.sh \
    files/config/zbr-config-gen.sh \
    files/config/zbr-default-caps-gen.sh /opt/

# Healthcheck, Usbreset & xcrun of the macOS host for the simulators
COPY --chown=androidusr:androidusr \
    files/healthcheck \
    files/util/xcrun /usr/local/bin/

COPY --chown=androidusr:androidusr \
    files/entrypoint.sh ${ENTRYPOINT_DIR}/

# Custom Mcloud patches of @appium/base-driver and appium (the grid registration), over the installed files
# Do not make backups because unpatched js files in the same folder might be used by Appium
COPY --chown=androidusr:androidusr \
    files/patch/node_modules/ ${APPIUM_HOME}/node_modules/
COPY --chown=androidusr:androidusr \
    files/patch/build/ ${APPIUM_HOME}/build/

ARG VERSION=dev
# the version of the image on the recording card
ENV IMAGE_VERSION="${VERSION}"
LABEL org.opencontainers.image.title="Zebrunner MCloud Appium" \
      org.opencontainers.image.description="Appium for the Android and iOS devices of Zebrunner MCloud" \
      org.opencontainers.image.source="https://github.com/zebrunner/appium" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.version="${VERSION}"

# The entrypoint is PID 1 to handle SIGTERM: no ENTRYPOINT of the base image (e.g. sh -c) runs it
ENTRYPOINT []
CMD ["/opt/entrypoint/entrypoint.sh"]

# Appium starts in 10-30 s, an iOS container waits for WDA up to DEVICE_TIMEOUT; every 5 s while the container starts,
# then every 30 s: docker does not act on unhealthy, and every check is a docker exec of ~60 ms of CPU, which adds up on a
# host with many devices (the connector reconnects an offline Android device itself every ADB_POLLING_SEC)
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --start-interval=5s --retries=3 CMD ["healthcheck"]

# ==============================
# Stage 2 - Appium Image Plugin
# ==============================
FROM appium AS appium-image

ARG EXTRA_MODULE_DIR=/opt/appium-extra
ENV APPIUM_PLUGINS=images \
    NODE_PATH=${EXTRA_MODULE_DIR}/node_modules:${APPIUM_HOME}/node_modules

USER root
RUN mkdir -p ${EXTRA_MODULE_DIR} && \
    chown -R androidusr:androidusr ${EXTRA_MODULE_DIR}
USER androidusr

# The images plugin and sharp in EXTRA_MODULE_DIR exactly as files/npm/images has them (as the drivers of APPIUM_HOME:
# npm ci of the lockfile without install scripts, sharp has prebuilt binaries); the plugin is linked into APPIUM_HOME
# and the Appium of APPIUM_HOME into EXTRA_MODULE_DIR as its peer. Appium finds the plugin when it reads APPIUM_HOME
# again: its record of the extensions of the appium stage is removed.
COPY --chown=androidusr:androidusr files/npm/images/package.json files/npm/images/package-lock.json ${EXTRA_MODULE_DIR}/
RUN --mount=type=bind,source=files/npm/exact-tree.js,target=/tmp/exact-tree.js \
    npm ci --prefix ${EXTRA_MODULE_DIR} --ignore-scripts --legacy-peer-deps --no-audit --no-fund \
        --update-notifier=false --loglevel=error && \
    node /tmp/exact-tree.js ${EXTRA_MODULE_DIR} && \
    ln -s ${APPIUM_HOME} ${EXTRA_MODULE_DIR}/node_modules/appium && \
    ln -s ${EXTRA_MODULE_DIR}/node_modules/@appium/images-plugin ${APPIUM_HOME}/node_modules/@appium/images-plugin && \
    rm ${APPIUM_HOME}/node_modules/.cache/appium/extensions.yaml && \
    appium plugin list && \
    npm cache clean --force

# Check build
RUN node -p "process.env.NODE_PATH" && \
    node -p "require.resolve('sharp')" && \
    node -e "const s=require('sharp'); \
    console.log('Sharp version:'); \
    console.log(JSON.stringify({versions:s.versions.sharp, concurrency:s.concurrency(), platform: process.platform, arch: process.arch}, null, 2))"
