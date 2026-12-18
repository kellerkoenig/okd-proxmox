#!/usr/bin/env bats
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The okd-proxmox Authors
#
# Smoke test of every built-in hook against a generic oc mock: no syntax,
# jq or unbound-variable errors, exit code 0 or 2, in both catalog profiles.

setup() {
	load test_helper
	# The real timeout (test/mocks has a network-probe stub of the same name).
	TIMEOUT=$(PATH=/usr/bin:/bin command -v timeout)
	use_mocks
	export PATH="${OKD_PVE_ROOT}/test/mocks/hook-oc:${PATH}"
	export OKD_PVE_LIB_DIR=${OKD_PVE_ROOT}/lib OKD_PVE_BIN=/bin/true OKD_PVE_CLUSTER_DIR=${BATS_TEST_TMPDIR}
	export OKD_PVE_CLUSTER_NAME=small OKD_PVE_BASE_DOMAIN=example.com OKD_PVE_OKD_VERSION=5.0.0-okd-scos.3
	export OKD_PVE_INFRA_TAINT_KEY=node-role.kubernetes.io/infra OKD_PVE_INFRA_TAINT_VALUE=reserved
	export OKD_PVE_INFRA_TAINT_EFFECTS=NoSchedule OKD_PVE_INFRA_NODE_COUNT=3 OKD_PVE_STORAGE_CLASS=example-sc
	export OCLIB_POLL_INTERVAL=1 KUBECONFIG=/dev/null
}

run_hook() {
	run "${TIMEOUT}" -k 2 30 setsid "${OKD_PVE_ROOT}/hooks/$1" </dev/null
	refute_output --partial "jq: error"
	refute_output --partial "syntax error"
	refute_output --partial "unbound variable"
	refute_output --partial "command not found"
	[[ ${status} == 0 || ${status} == 2 ]] || {
		echo "exit ${status}: ${output}" >&2
		return 1
	}
}

@test "every built-in hook runs cleanly (profile redhat)" {
	export OKD_PVE_CATALOG_PROFILE=redhat ALERTMANAGER_WEBHOOK_URL=https://hooks.example.com/alert
	local h
	for h in "${OKD_PVE_ROOT}"/hooks/[0-9]*.sh; do
		[[ ${h##*/} == 10-* ]] && continue # delegates to okd-pve itself
		run_hook "${h##*/}"
	done
}

@test "every built-in hook runs cleanly (profile okderators)" {
	export OKD_PVE_CATALOG_PROFILE=okderators
	local h
	for h in "${OKD_PVE_ROOT}"/hooks/[0-9]*.sh; do
		[[ ${h##*/} == 10-* ]] && continue
		run_hook "${h##*/}"
	done
}

@test "the ingress hook pins routers to infra nodes with tolerations" {
	run_hook 30-ingress-controller.sh
	run grep -o 'patch ingresscontroller/default --type merge -p .*' "${MOCK_LOG}"
	assert_output --partial '"nodePlacement":{"nodeSelector":{"matchLabels":{"node-role.kubernetes.io/infra":""}}'
	assert_output --partial '"key":"node-role.kubernetes.io/infra","operator":"Equal","value":"reserved","effect":"NoSchedule"'
	assert_output --partial '"replicas":2'
}

@test "the monitoring hook drops fields the operator rejects and retries" {
	local fake=${BATS_TEST_TMPDIR}/bin
	mkdir -p "${fake}"
	cat >"${fake}/oc" <<'SH'
#!/usr/bin/env bash
echo "oc $*" >>"${MOCK_LOG}"
if [[ " $* " == *" --dry-run=server "* ]]; then
	sel=$(yq '.data."config.yaml"' | yq '.prometheusOperatorAdmissionWebhook.nodeSelector // ""')
	if [[ -n ${sel} && ${sel} != '""' ]]; then
		echo 'error unmarshaling: unknown field "prometheusOperatorAdmissionWebhook.nodeSelector"' >&2
		exit 1
	fi
	exit 0
fi
exec "$(dirname "$0")/../../../test/mocks/hook-oc/oc" "$@"
SH
	sed -i "s|\$(dirname \"\$0\")/../../../test/mocks/hook-oc/oc|${OKD_PVE_ROOT}/test/mocks/hook-oc/oc|" "${fake}/oc"
	chmod +x "${fake}/oc"
	PATH=${fake}:${PATH} run_hook 40-monitoring.sh
	assert_output --partial "skipping prometheusOperatorAdmissionWebhook.nodeSelector: not supported by this OKD version"
	assert_output --partial "cluster-monitoring-config applied"
}

@test "the alertmanager hook writes Slack/Mattermost receivers with a critical route" {
	export ALERTMANAGER_WEBHOOK_URL=https://chat.example.com/hooks/secret-token
	export ALERTMANAGER_CHANNEL=alerts ALERTMANAGER_CRITICAL_USERNAME=Critical ALERTMANAGER_PROXY_URL=http://proxy.example.com:3128
	run_hook 45-alertmanager-receiver.sh
	assert_output --partial "Alertmanager receiver configured (slack, channel alerts, via proxy)"
	refute_output --partial "secret-token"
	run yq -o json '.' <(sed -n '/^global:/,/^oc /p' "${MOCK_LOG}" | grep -v '^oc ')
	assert_success
	local cfg=${output}
	run jq -r '[.route.routes[] | "\(.matchers[0])>\(.receiver)"] | join(" ")' <<<"${cfg}"
	assert_output "alertname = Watchdog>watchdog severity = critical>critical"
	run jq -r '.receivers[] | select(.name == "critical") | .slack_configs[0] | "\(.channel) \(.username) \(.link_names) \(.http_config.proxy_url)"' <<<"${cfg}"
	assert_output "alerts Critical true http://proxy.example.com:3128"
	run jq -r '.receivers[] | select(.name == "default") | .slack_configs[0] | "\(.channel) \(.username // "-") \(.api_url)"' <<<"${cfg}"
	assert_output "alerts - https://chat.example.com/hooks/secret-token"
}

@test "the alertmanager hook keeps the plain webhook format on request" {
	export ALERTMANAGER_WEBHOOK_URL=https://hooks.example.com/alert ALERTMANAGER_RECEIVER_TYPE=webhook
	run_hook 45-alertmanager-receiver.sh
	run yq -o json '.' <(sed -n '/^global:/,/^oc /p' "${MOCK_LOG}" | grep -v '^oc ')
	run jq -r '([.receivers[].name] | join(" ")), .receivers[0].webhook_configs[0].url' <<<"${output}"
	assert_output $'default watchdog\nhttps://hooks.example.com/alert'
	export ALERTMANAGER_RECEIVER_TYPE=teams
	run "${OKD_PVE_ROOT}/hooks/45-alertmanager-receiver.sh"
	assert_failure 1
	assert_output --partial "must be slack or webhook"
}

@test "the monitoring hook enables user AlertmanagerConfig and sets UWM Prometheus requests" {
	export MONITORING_UWM_PROMETHEUS_CPU_REQUEST=200m MONITORING_UWM_PROMETHEUS_MEMORY_REQUEST=2Gi
	run_hook 40-monitoring.sh
	run grep -A2 'enableUserAlertmanagerConfig' "${MOCK_LOG}"
	assert_output --partial "enableUserAlertmanagerConfig: true"
	run grep -A3 'requests:' "${MOCK_LOG}"
	assert_output --partial "cpu: 200m"
	assert_output --partial "memory: 2Gi"
}

@test "the ClusterResourceOverride hook omits limitCPUToMemoryPercent when set to 0" {
	export OKD_PVE_CATALOG_PROFILE=redhat CRO_CPU_PERCENT=10 CRO_MEMORY_PERCENT=25 CRO_LIMIT_CPU_TO_MEMORY_PERCENT=0
	run_hook 52-operator-cluster-resource-override.sh
	run grep -o '"podResourceOverride":{"spec":{[^}]*}' <(jq -c . <(sed -n '/^{$/,/^}$/p' "${MOCK_LOG}") 2>/dev/null)
	assert_output '"podResourceOverride":{"spec":{"memoryRequestToLimitPercent":25,"cpuRequestToLimitPercent":10}'
}

@test "the Infinispan hook subscribes from community-operators for all namespaces" {
	export OKD_PVE_CATALOG_PROFILE=redhat
	run_hook 57-operator-infinispan.sh
	assert_success
	run sed -n '/kind: Subscription/,/installPlanApproval/p' "${MOCK_LOG}"
	assert_output --partial "namespace: openshift-operators"
	assert_output --partial "source: community-operators"
	assert_output --partial "channel: stable"
	run grep -c "kind: OperatorGroup" "${MOCK_LOG}"
	assert_output 0
}

@test "the Infinispan hook follows a pinned channel" {
	export OKD_PVE_CATALOG_PROFILE=redhat OKD_PVE_OP_INFINISPAN_CHANNEL=2.3.x HOOK_OC=${OKD_PVE_ROOT}/test/mocks/hook-oc/oc
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	cat >"${BATS_TEST_TMPDIR}/bin/oc" <<'SH'
#!/usr/bin/env bash
case " $* " in
*" get packagemanifests "*)
	jq -n '{items: [{metadata: {name: "infinispan"}, status: {defaultChannel: "stable",
		channels: (["2.3.x", "stable"] | map({name: ., currentCSVDesc: {installModes: [{type: "AllNamespaces", supported: true}]}}))}}]}'
	;;
*) exec "${HOOK_OC}" "$@" ;;
esac
SH
	chmod +x "${BATS_TEST_TMPDIR}/bin/oc"
	PATH=${BATS_TEST_TMPDIR}/bin:${PATH} run_hook 57-operator-infinispan.sh
	assert_success
	run sed -n '/kind: Subscription/,/installPlanApproval/p' "${MOCK_LOG}"
	assert_output --partial "channel: 2.3.x"
}

@test "the Infinispan hook warns when the catalog lacks the package" {
	export OKD_PVE_CATALOG_PROFILE=redhat HOOK_OC=${OKD_PVE_ROOT}/test/mocks/hook-oc/oc
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	cat >"${BATS_TEST_TMPDIR}/bin/oc" <<'SH'
#!/usr/bin/env bash
case " $* " in
*" get packagemanifests "*) echo '{"items":[]}' ;;
*) exec "${HOOK_OC}" "$@" ;;
esac
SH
	chmod +x "${BATS_TEST_TMPDIR}/bin/oc"
	PATH=${BATS_TEST_TMPDIR}/bin:${PATH} run_hook 57-operator-infinispan.sh
	assert_failure 2
	assert_output --partial "package infinispan is not in catalog community-operators"
	run grep -qs "kind: Subscription" "${MOCK_LOG}"
	assert_failure
}

@test "the etcd backup hook uses the retain class, runs on control plane nodes and takes a first backup" {
	export ETCD_BACKUP_TIMEZONE=Europe/Berlin ETCD_BACKUP_KEEP=5
	run_hook 56-etcd-backup.sh
	assert_output --partial "StorageClass example-sc-retain"
	assert_output --partial "keeps 5"
	# the JSON in the log without whitespace
	run tr -d ' \n\t' <"${MOCK_LOG}"
	assert_output --partial '"timeZone":"Europe/Berlin"'
	assert_output --partial '"nodeSelector":{"node-role.kubernetes.io/control-plane":""}'
	assert_output --partial '{"name":"HTTP_PROXY","value":"http://proxy.example.com:3128"}'
	assert_output --partial '{"name":"KEEP","value":"5"}'
	run grep -E 'create job etcd-backup-okd-pve-[0-9]+ --from=cronjob/etcd-backup' "${MOCK_LOG}"
	assert_success
}

@test "the etcd backup hook refuses a bad ETCD_BACKUP_KEEP" {
	export ETCD_BACKUP_KEEP=0
	run "${OKD_PVE_ROOT}/hooks/56-etcd-backup.sh"
	assert_failure 1
	assert_output --partial "ETCD_BACKUP_KEEP must be a positive number"
}

@test "the GitOps hook without a repository installs Argo CD only" {
	export OKD_PVE_CATALOG_PROFILE=redhat
	run_hook 60-gitops.sh
	assert_output --partial "No GITOPS_REPO_URL set"
	run grep -c 'kind: Application$' "${MOCK_LOG}"
	assert_output 0
	run grep -o 'patch gitopsservice/cluster --type merge -p .*' "${MOCK_LOG}"
	assert_output --partial '"runOnInfra":true'
	assert_output --partial '"nodeSelector":{"node-role.kubernetes.io/infra":""}'
}

@test "the GitOps hook recreates an application controller pod stuck with an outdated revision" {
	export OKD_PVE_CATALOG_PROFILE=redhat HOOK_OC=${OKD_PVE_ROOT}/test/mocks/hook-oc/oc
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	cat >"${BATS_TEST_TMPDIR}/bin/oc" <<'SH'
#!/usr/bin/env bash
case " $* " in
*" rollout status statefulset/openshift-gitops-application-controller "*)
	echo "oc $*" >>"${MOCK_LOG}"
	grep -q 'delete pod openshift-gitops-application-controller-0' "${MOCK_LOG}"
	;;
*" get statefulset openshift-gitops-application-controller "*) echo rev-new ;;
*" get pod openshift-gitops-application-controller-0 "*)
	echo '{"status":{"phase":"Pending"},"metadata":{"labels":{"controller-revision-hash":"rev-old"}}}'
	;;
*) exec "${HOOK_OC}" "$@" ;;
esac
SH
	chmod +x "${BATS_TEST_TMPDIR}/bin/oc"
	PATH=${BATS_TEST_TMPDIR}/bin:${PATH} run_hook 60-gitops.sh
	assert_success
	assert_output --partial "Recreating openshift-gitops-application-controller-0: Pending with an outdated revision"
	run grep -c 'delete pod openshift-gitops-application-controller-0' "${MOCK_LOG}"
	assert_output 1
}

@test "the GitOps hook raises the Dex memory limit, unless it is set empty" {
	export OKD_PVE_CATALOG_PROFILE=redhat HOOK_OC=${OKD_PVE_ROOT}/test/mocks/hook-oc/oc
	mkdir -p "${BATS_TEST_TMPDIR}/bin"
	cat >"${BATS_TEST_TMPDIR}/bin/oc" <<'SH'
#!/usr/bin/env bash
case " $* " in
*" get argocd openshift-gitops -o jsonpath={.spec.sso.provider} "*) echo dex ;;
*) exec "${HOOK_OC}" "$@" ;;
esac
SH
	chmod +x "${BATS_TEST_TMPDIR}/bin/oc"
	PATH=${BATS_TEST_TMPDIR}/bin:${PATH} run_hook 60-gitops.sh
	assert_success
	run grep -o 'patch argocd/openshift-gitops --type merge -p .*' "${MOCK_LOG}"
	assert_output --partial '{"spec":{"sso":{"dex":{"resources":{"limits":{"memory":"512Mi"}}}}}}'

	: >"${MOCK_LOG}"
	GITOPS_DEX_MEMORY_LIMIT='' PATH=${BATS_TEST_TMPDIR}/bin:${PATH} run_hook 60-gitops.sh
	assert_success
	run grep -c '"dex"' "${MOCK_LOG}"
	assert_output 0
}

@test "the GitOps hook refuses a bad GITOPS_DEX_MEMORY_LIMIT" {
	export GITOPS_DEX_MEMORY_LIMIT=512M
	run "${OKD_PVE_ROOT}/hooks/60-gitops.sh"
	assert_failure 1
	assert_output --partial "GITOPS_DEX_MEMORY_LIMIT must be a size like 512Mi or 1Gi (got 512M)"
}

@test "the GitOps hook bootstraps an Application and keeps the credentials out of the output" {
	export OKD_PVE_CATALOG_PROFILE=redhat GITOPS_REPO_URL=https://git.example.com/platform/clusters.git
	export GITOPS_REPO_USERNAME=deploy GITOPS_REPO_PASSWORD=s3cr3t-t0ken GITOPS_PRUNE=true
	run_hook 60-gitops.sh
	assert_success
	refute_output --partial "s3cr3t-t0ken"
	assert_output --partial "Application bootstrap: Synced"
	run tr -d ' \n\t' <"${MOCK_LOG}"
	assert_output --partial '"argocd.argoproj.io/secret-type":"repository"'
	run cat "${MOCK_LOG}"
	assert_output --partial "path: clusters/small"
	assert_output --partial "prune: true"
}

@test "the GitOps hook needs a key file for ssh repositories" {
	export GITOPS_REPO_URL=git@git.example.com:platform/clusters.git
	run "${OKD_PVE_ROOT}/hooks/60-gitops.sh"
	assert_failure 1
	assert_output --partial "GITOPS_REPO_SSH_KEY_FILE is not set"
}
