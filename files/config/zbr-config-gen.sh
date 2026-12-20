#!/bin/bash
# Prints the Selenium Grid 3 node config of the device for mcloud-grid (Appium --nodeconfig).
# jq builds the JSON: the strings are escaped, a wrong number fails the script.
# NODE_REGISTRATION_TOKEN (the node token of the host) goes to "custom", jq reads it from the environment, not from
# its command line; with it the node takes a hub token of mcloud-grid ("nodeAuth") and sends it in the checks of its
# registration ("nodeCheck"). SELENIUM_PROTOCOL is the protocol
# of the hub: https registers with the TLS trust of MCloud (MCLOUD_TLS_PIN, MCLOUD_CA_PEM).
#IMPORTANT!!! Don't print anything else to stdout otherwise you corrupt the generated json

# the logger of the image, files/util/logger.sh when the script runs from the repository (tests/config_test.sh)
loggerSh=/opt/logger.sh
[[ -f "$loggerSh" ]] || loggerSh="$(dirname "$0")/../util/logger.sh"
# shellcheck source=../util/logger.sh
. "$loggerSh"

# number <name> <value>: prints the value if it is a non-negative integer, otherwise an error and exit 1
number() {
  if [[ ! "$2" =~ ^[0-9]+$ ]]; then
    logger "ERROR" "$1 must be a number, got '$2'" >&2
    exit 1
  fi
  echo "$2"
}

# convert to lower case using Linux/Mac compatible syntax (bash v3.2)
PLATFORM_NAME="$(printf '%s' "$PLATFORM_NAME" | tr '[:upper:]' '[:lower:]')"

adbPort="$(number ADB_PORT "$ADB_PORT")" || exit 1
appiumPort="$(number APPIUM_PORT "$APPIUM_PORT")" || exit 1
hubPort="$(number SELENIUM_PORT "$SELENIUM_PORT")" || exit 1
hubProtocol="${SELENIUM_PROTOCOL:-http}"
if [[ ! "$hubProtocol" =~ ^(http|https)$ ]]; then
  logger "ERROR" "SELENIUM_PROTOCOL must be http or https, got '${hubProtocol}'" >&2
  exit 1
fi
unregisterIfStillDownAfter="$(number UNREGISTER_IF_STILL_DOWN_AFTER "$UNREGISTER_IF_STILL_DOWN_AFTER")" || exit 1

jq -n \
  --arg deviceName "$DEVICE_NAME" \
  --arg deviceType "$DEVICETYPE" \
  --arg platformName "$PLATFORM_NAME" \
  --arg platformVersion "$PLATFORM_VERSION" \
  --arg udid "$DEVICE_UDID" \
  --arg automationName "$AUTOMATION_NAME" \
  --arg host "$STF_PROVIDER_HOST" \
  --arg hubHost "$SELENIUM_HOST" \
  --arg hubProtocol "$hubProtocol" \
  --argjson adbPort "$adbPort" \
  --argjson port "$appiumPort" \
  --argjson hubPort "$hubPort" \
  --argjson unregisterIfStillDownAfter "$unregisterIfStillDownAfter" \
  '{
    "capabilities": [
      {
        "maxInstances": 1,
        "deviceName": $deviceName,
        "deviceType": $deviceType,
        "platformName": $platformName,
        "platformVersion": $platformVersion,
        "udid": $udid,
        "adb_port": $adbPort,
        "automationName": $automationName
      }
    ],
    "configuration": {
      "proxy": "com.zebrunner.mcloud.grid.MobileRemoteProxy",
      "url": "http://\($host):\($port)/wd/hub",
      "host": $host,
      "port": $port,
      "hubProtocol": $hubProtocol,
      "hubHost": $hubHost,
      "hubPort": $hubPort,
      "maxSession": 1,
      "register": true,
      "registerCycle": 5000,
      "cleanUpCycle": 5000,
      "timeout": 150,
      "browserTimeout": 0,
      "nodeStatusCheckTimeout": 5000,
      "nodePolling": 5000,
      "role": "node",
      "unregisterIfStillDownAfter": $unregisterIfStillDownAfter,
      "downPollingLimit": 3,
      "debug": false,
      "servlets": [],
      "withoutServlets": [],
      "custom": (($ENV.NODE_REGISTRATION_TOKEN // "") as $token | if $token == "" then {} else {"registrationToken": $token, "nodeAuth": "hub-token-v1", "nodeCheck": "hub-token-v1"} end)
    }
  }'
