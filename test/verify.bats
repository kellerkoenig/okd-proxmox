#!/usr/bin/env bats
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The okd-proxmox Authors
#
# Cluster health check (lib/verify.sh).

setup() {
	load test_helper
	load_libs
	make_cluster large
	LOG_FILE=${BATS_TEST_TMPDIR}/test.log
	load_cluster
	WORKER=$(nodes_query '[.[] | select(.infra | not) | select(.roles | index("worker"))][0].name')
	export WORKER
	# router pods still on a worker, as after the installation
	oc() {
		jq -n --arg n "${WORKER}" '{items: [{metadata: {name: "router-default-1"}, spec: {nodeName: $n}}]}'
	}
	infra_misplaced_ds_pods() { :; }
}

@test "hook_selected finds built-in hooks with and without extension" {
	run hook_selected 30-ingress-controller
	assert_success
	run hook_selected 30-ingress-controller.sh
	assert_success
	run hook_selected 99-does-not-exist
	assert_failure
	yq_set '.hooks.builtin = ["10-infra-nodes"]'
	load_cluster
	run hook_selected 30-ingress-controller
	assert_failure
}

@test "routers on workers: warning after the hooks" {
	run vf_infra '{"items": []}' 0
	assert_success
	assert_output --partial "[WARN] Ingress router pods not on infra nodes: router-default-1@${WORKER}"
}

@test "routers on workers: skipped before the hooks when 30-ingress-controller runs" {
	run vf_infra '{"items": []}' 1
	assert_success
	assert_output --partial "[SKIP] Ingress router placement (hook 30-ingress-controller moves the routers to the infra nodes)"
	refute_output --partial "[WARN] Ingress router"
}

@test "routers on workers: warning before the hooks when 30-ingress-controller is not selected" {
	yq_set '.hooks.builtin = ["10-infra-nodes"]'
	load_cluster
	run vf_infra '{"items": []}' 1
	assert_output --partial "[WARN] Ingress router pods not on infra nodes"
}

@test "update channel: another major version is replaced, everything else stays" {
	assert_equal "$(update_channel_wanted stable-scos-4 5.0.0-okd-scos.8)" stable-scos-5
	assert_equal "$(update_channel_wanted stable-scos-4.22 5.0.0-okd-scos.8)" stable-scos-5
	assert_equal "$(update_channel_wanted fast-scos-4 5.1.0-okd-scos.1)" fast-scos-5
	assert_equal "$(update_channel_wanted stable-scos-4 4.22.0-okd-scos.10)" ""
	assert_equal "$(update_channel_wanted stable-scos-5.0 5.0.0-okd-scos.10)" ""
	assert_equal "$(update_channel_wanted "" 5.0.0-okd-scos.10)" ""
	assert_equal "$(update_channel_wanted my-own-channel 5.0.0-okd-scos.10)" ""
	assert_equal "$(update_channel_wanted stable-scos-4 "")" ""
}

@test "update channel: verify warns, create sets the channel of the major version" {
	export OC_LOG=${BATS_TEST_TMPDIR}/oc.log CHANNEL=stable-scos-4
	oc() {
		echo "$*" >>"${OC_LOG}"
		case "$*" in
		"get clusterversion version"*) jq -n --arg c "${CHANNEL}" '{spec: {channel: $c}, status: {desired: {version: "5.0.0-okd-scos.8"}}}' ;;
		esac
	}
	run vf_update_channel
	assert_output --partial "[WARN] Update channel stable-scos-4 offers no updates for OKD 5.0.0-okd-scos.8"
	assert_output --partial "oc adm upgrade channel stable-scos-5"
	run update_channel_fix
	assert_success
	run grep -c 'patch clusterversion version --type merge -p {"spec":{"channel":"stable-scos-5"}}' "${OC_LOG}"
	assert_output 1
	# a fitting channel is left alone
	: >"${OC_LOG}"
	CHANNEL=stable-scos-5.0
	run vf_update_channel
	assert_output --partial "[PASS] Update channel: stable-scos-5.0"
	update_channel_fix
	run grep -c patch "${OC_LOG}"
	assert_output 0
}

@test "time sync: the debug pod tolerates every taint (NoExecute infra taint)" {
	unset -f oc
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	cat >"${BATS_TEST_TMPDIR}/bin/oc" <<'MOCK'
#!/usr/bin/env bash
if [[ $1 == debug && $3 == "-o" ]]; then
	echo '{"kind":"Pod","spec":{"nodeName":"n","containers":[{"name":"c"}]}}'
elif [[ $1 == debug && $2 == "-f" ]]; then
	jq -e '.spec.tolerations == [{"operator":"Exists"}]' >/dev/null || exit 1
	echo "Leap status     : Normal"
fi
MOCK
	chmod +x "${BATS_TEST_TMPDIR}/bin/oc"
	PATH=${BATS_TEST_TMPDIR}/bin:${PATH}
	run vf_time_sync '{"items": [{"metadata": {"name": "infra-0"}}, {"metadata": {"name": "worker-0"}}]}'
	assert_success
	assert_output --partial "[PASS] Time synchronised on all nodes (chrony)"
}
