#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The okd-proxmox Authors
#
# Infinispan operator (package "infinispan" from the community-operators
# catalog) for all namespaces. Only the operator: Infinispan clusters
# (kind Infinispan, infinispan.org/v1) belong to the applications.
#
# Needs the catalog: OPERATORHUB_ENABLE="community-operators" (hook
# 20-operatorhub-catalogs). The images come from quay.io.
#
#   OKD_PVE_OP_INFINISPAN_CHANNEL    default: the package's default channel
#                                    (stable); pin one, e.g. 2.3.x, for
#                                    reproducible operator versions (each
#                                    channel supports its own Infinispan
#                                    server versions, spec.version)
#   OKD_PVE_OP_INFINISPAN_NAMESPACE  default: openshift-operators (all
#                                    namespaces); another namespace watches
#                                    only itself
#   OKD_PVE_OP_INFINISPAN_PACKAGE / _SOURCE
#                                    e.g. datagrid / redhat-operators for
#                                    Red Hat Data Grid (needs a subscription)
#
# A catalog without the package is a warning (exit 2), not a failure: a new
# catalog version can lack the package for a while.
set -euo pipefail
# shellcheck source=../lib/oclib.sh
source "${OKD_PVE_LIB_DIR:?run via okd-pve hooks run}/oclib.sh"
# shellcheck source=../lib/catalog.sh
source "${OKD_PVE_LIB_DIR}/catalog.sh"

coords=$(operator_coordinates infinispan)
read -r pkg _ _ source <<<"${coords}"

if ! oc get packagemanifests -n openshift-marketplace -l "catalog=${source}" -o json 2>/dev/null |
	jq -e --arg p "${pkg}" 'any(.items[]; .metadata.name == $p)' >/dev/null; then
	echo "WARNING: package ${pkg} is not in catalog ${source}; the Infinispan operator is not installed." >&2
	echo "         Is the catalog enabled (OPERATORHUB_ENABLE, hook 20-operatorhub-catalogs) and does its version contain ${pkg}?" >&2
	echo "         Check: oc get packagemanifests -l catalog=${source} | grep ${pkg}" >&2
	exit 2
fi

install_operator_by_key infinispan
