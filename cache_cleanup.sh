#!/usr/bin/env bash
set -x

source logging.sh
source common.sh
source validation.sh

early_cleanup_validation

rm -rf "$HOME/.cache/openshift-installer"
# oc-mirror workspaces for OPENSHIFT_ADDITIONAL_RELEASE_IMAGES
rm -rf "${WORKING_DIR}/oc-mirror-additional"
