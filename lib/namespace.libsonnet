/*
    Namespace-wide defaults.

    LimitRange (added 24 Dec 2026, audit IN-7): every WiseFood workload now
    states its own requests and limits, so this only catches what does not —
    a new component added without them, or a one-off pod started by hand.
    Without it such a pod runs BestEffort: first to be evicted under memory
    pressure, and free to grow until the node runs out. The default limit is
    generous on purpose: it is a backstop, not a sizing decision. A one-off
    pod that needs more (a restore, say) should set its own resources.
*/
local k = import "k.libsonnet";

{
    generate_manifest(pim, config): {
        limit_range: {
            apiVersion: "v1",
            kind: "LimitRange",
            metadata: { name: "wisefood-defaults" },
            spec: {
                limits: [{
                    type: "Container",
                    defaultRequest: { cpu: "50m", memory: "128Mi" },
                    default: { memory: "2Gi" },
                }],
            },
        },
    },
}
