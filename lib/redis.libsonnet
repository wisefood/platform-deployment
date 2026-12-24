local k = import "k.libsonnet";
local hardening = import "hardening.libsonnet";

local urllib = "urllib.libsonnet";
local podinit = import "podinit.libsonnet";
local pvol = import "pvolumes.libsonnet";
local svcs = import "services.libsonnet";

local deploy = k.apps.v1.deployment;
local stateful = k.apps.v1.statefulSet;
local container = k.core.v1.container;
local containerPort = k.core.v1.containerPort;
local servicePort = k.core.v1.servicePort;
local volumeMount = k.core.v1.volumeMount;
local pod = k.core.v1.pod;
local vol = k.core.v1.volume;
local service = k.core.v1.service;
local cm = k.core.v1.configMap;
local secret = k.core.v1.secret;



local redis_deployment(pim) = deploy.new(
   name="redis",
    containers = [
        container.new('redis', pim.images.REDIS)
        + hardening.pullPolicy(pim.images.REDIS)

        + container.livenessProbe.exec.withCommand(
            ["/usr/local/bin/redis-cli", "-e", "QUIT"]
            )
        + container.livenessProbe.withInitialDelaySeconds(30)
        + container.livenessProbe.withPeriodSeconds(10)

        + container.readinessProbe.exec.withCommand(
            ["/usr/local/bin/redis-cli", "-e", "QUIT"]
            )
        + container.readinessProbe.withInitialDelaySeconds(30)
        + container.readinessProbe.withPeriodSeconds(10)

        // Expose 
        + container.withPorts([
            containerPort.newNamed(pim.ports.REDIS, "redis"),
        ])
        // Caches (API, RecipeWrangler recipes, DB 7) and the catalog's
        // embedding queue (DB 2). Measured 11 MiB, 24 Dec 2026. The limit
        // also covers the fork Redis makes for its periodic RDB snapshot.
        + hardening.resources("50m", "64Mi", "512Mi")
        // The official image starts as root only to chown /data and drop to
        // the `redis` user (uid 999); started as 999 it skips both, and /data
        // already belongs to it.
        + hardening.securityContext.nonRoot(999)

    ],
    podLabels = {
        'app.kubernetes.io/name': 'data-catalog',
        'app.kubernetes.io/component': 'redis',
    }
)
+ hardening.noServiceAccountToken(deploy)
;


{
    generate_manifest(pim, config): {
        local redis_dep = redis_deployment(pim),
        redis: [
            redis_dep,
            svcs.serviceFor(redis_dep)
        ],
    }
}