/*
    Alerts for wf-prod, picked up by the cluster's kube-prometheus-stack
    (its Prometheus selects PrometheusRules labelled
    release=kube-prometheus-stack in any namespace).

    Added 24 Dec 2026 (audit IN-18, and to watch the memory limits set the
    same day). The stack's own KubePersistentVolumeFillingUp fires only below
    3% free, which on these volumes is minutes of warning: on 14 Dec a restore
    filled db-rw and Postgres PANICked. MinIO holds live objects and the
    manual dumps on one 15 GB volume, 74% full that day.

    Where alerts are delivered is Alertmanager's configuration, which lives
    outside this repo (monitoring namespace).
*/
local volume_used = 'kubelet_volume_stats_used_bytes{namespace="wf-prod"} / kubelet_volume_stats_capacity_bytes{namespace="wf-prod"}';

{
    generate_manifest(pim, config): {
        rules: {
            apiVersion: "monitoring.coreos.com/v1",
            kind: "PrometheusRule",
            metadata: {
                name: "wisefood-alerts",
                labels: { release: "kube-prometheus-stack" },
            },
            spec: {
                groups: [
                    {
                        name: "wisefood.storage",
                        rules: [
                            {
                                alert: "WiseFoodVolumeFilling",
                                expr: volume_used + " > 0.80",
                                "for": "15m",
                                labels: { severity: "warning" },
                                annotations: {
                                    summary: "A WiseFood volume is over 80% full",
                                    description: "{{ $labels.persistentvolumeclaim }} is {{ $value | humanizePercentage }} full. Free space or expand the claim before it fills (a full Postgres volume stops every service using it).",
                                },
                            },
                            {
                                alert: "WiseFoodVolumeAlmostFull",
                                expr: volume_used + " > 0.90",
                                "for": "5m",
                                labels: { severity: "critical" },
                                annotations: {
                                    summary: "A WiseFood volume is over 90% full",
                                    description: "{{ $labels.persistentvolumeclaim }} is {{ $value | humanizePercentage }} full.",
                                },
                            },
                        ],
                    },
                    {
                        name: "wisefood.memory",
                        rules: [
                            {
                                // The memory limits are new (IN-7): an OOM kill
                                // means one of them is too low, or a leak.
                                alert: "WiseFoodContainerOOMKilled",
                                expr: '(kube_pod_container_status_last_terminated_reason{namespace="wf-prod", reason="OOMKilled"} == 1) and on (namespace, pod, container) (increase(kube_pod_container_status_restarts_total{namespace="wf-prod"}[30m]) > 0)',
                                labels: { severity: "warning" },
                                annotations: {
                                    summary: "A WiseFood container was killed for exceeding its memory limit",
                                    description: "{{ $labels.pod }}/{{ $labels.container }} was OOM-killed in the last 30 minutes. Check its working set in Grafana and raise the limit in platform-deployment if it was legitimate use.",
                                },
                            },
                        ],
                    },
                ],
            },
        },
    },
}
